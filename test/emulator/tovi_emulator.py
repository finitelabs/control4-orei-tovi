#!/usr/bin/env python3
"""OREI ToVi (X4UH-CB) controller emulator.

Serves the TOV command line over Telnet the way the FW 1.10.03 API reference
documents it, so the driver can run on a real Control4 controller without OREI
hardware: CR-terminated commands, [SUCCESS]/[ERROR] replies with an empty line
after them, column-padded status blocks, a prompt with no trailing newline, silent
GUEST entry, EXITGUEST, and the RESET confirmation questions. Routing, health and
the settings the status blocks print are stateful, so what the driver sets shows
up in the next status query, and endpoints can be taken offline.

It has ONE command line however many Telnet clients connect: every client's input
feeds the same parser, every client sees all of its output, and guest mode belongs
to the command line, not to the client that asked for it. While it lasts, whatever
any client sends goes out of the endpoint's RS-232 port, and closing a connection
does not end it; only EXITGUEST does. That is the model that reproduces a log from
a real X4UH-CB line for line. The API reference instead says guest mode belongs to
the session that asked for it, and --guest-per-session does that: only that
client's input goes to the port, only it sees what the port sends, the other
clients keep the command line, and guest mode also ends when that client
disconnects.

A real X4UH-CB refused TOV SET DEC n SWITCH m RS232 for a decoder whose port was
set GUEST ON, which the reference does not mention; that is modelled too.

The reference shows nothing printed on connect, only that commands are entered at
the prompt, so the welcome line sent in front of the first prompt is a guess.
--banner prompt sends the prompt alone and --banner none sends nothing at all.

Every command is logged, which is the point when testing pass-through: bind a real
Control4 IR or serial device driver to the driver's endpoint bindings and the log
shows exactly what reaches the controller (Pronto words, serial bytes).

test/tovi_fixtures.lua is the in-process emulator the unit tests use. It has the
same command line, plus options for what the firmware may do differently. Some of
them are here too: --exit-closes hangs up on a client that sends EXITGUEST at a
normal prompt, which is what a real X4UH-CB did to a driver that sent it on
connect; --no-cr-prompt prints no prompt for an empty line; --no-blank-line prints
the prompt straight after a one-line reply; and --no-sendguest rejects SENDGUEST
the way firmware older than 1.10.03 does.

Usage:
    python3 test/emulator/tovi_emulator.py [--port 2323] [--encoders 4] [--decoders 4]
        [--exit-closes] [--no-cr-prompt] [--no-blank-line] [--no-sendguest]
        [--guest-per-session] [--banner welcome|prompt|none]

While it runs, type on stdin:
    offline dec 2 | online dec 2 | signal enc 1 off | hdmi dec 1 off
    route dec 1 enc 3            (a change made "elsewhere", e.g. the web GUI)
    serial dec 1 VOL 22\\r        (bytes from the device on an endpoint's RS-232 port)
    remove enc 4 | add enc 4 | status | quiet on|off (stop answering) | help
"""

import argparse
import asyncio
import re
import sys
import time

PROMPT = b"X4UH-CB> "
RULE = "=" * 64
BAUD_RATES = [300, 600, 1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200]
SIGNALS = {
    "VIDEO": "video",
    "AUDIO": "audio",
    "IR": "ir",
    "RS232": "serial",
    "USB": "usb",
    "CEC": "cec",
}
IAC, DO, WILL = 255, 253, 251
EXIT_TOKEN = b"EXITGUEST"
HELP = (
    "/*Help And Status Commands*/\r\n"
    "?/HELP: Print help information.\r\n"
    "TOV GET STATUS: Get all status."
)
RESET_SCOPES = {
    "TOV SET RESET": "system",
    "TOV SET RESET NETWORK": "network config",
    "TOV SET RESET ALL": "system and network",
}
GET_OBJECTS = ("STATUS", "ENC", "DEC", "WALL", "SEARCH", "GPIO")

# The reference shows each of these replies for one value only, so the wording
# for the others is a guess: the resolution names after Bypass come from its
# parameter list, and "Show", "close", "ANA", "In" and level 1 from its keywords.
RESOLUTIONS = [
    "Bypass",
    "1080p50",
    "1080p60",
    "720p50",
    "720p60",
    "2160p24",
    "2160p30",
    "2160p50",
    "2160p60",
    "1280x1024",
    "1360x768",
    "1440x900",
    "1680x1050",
    "1920x1200",
]
GPIO_LEVELS = {"LOW": 0, "HIGH": 1}


def pad_ip(ip):
    return ".".join(f"{int(octet):03d}" for octet in ip.split("."))


def on_off(value):
    return "On" if value else "Off"


def unknown(family):
    return f'[ERROR]{family} unknow param. Type "HELP" for more reference.'


def match(pattern, text):
    """re.match for a command, where only ASCII counts as digit, letter or space."""
    return re.match(pattern, text, re.ASCII)


def log(message):
    print(f"{time.strftime('%H:%M:%S')} {message}", flush=True)


class Endpoint:
    def __init__(self, kind, eid, name):
        self.kind = kind
        self.id = eid
        self.name = name
        self.online = True
        self.signal = True
        self.hdmi = True
        self.mode = "MX"
        self.resolution = 0
        self.output = True
        self.mute = False
        self.audio = "HDMI"
        self.guest_on = False
        self.guest_baud = 9
        self.guest_bits = "8n1"
        base = 10 if kind == "ENC" else 20
        self.ip = f"169.254.{base}.{eid}"
        self.mac = f"6C:DF:FB:00:{base:02X}:{eid:02X}"
        self.type = "X4UH-UC-ETX" if kind == "ENC" else "X4UH-KVM-ERX"
        self.routes = {field: 0 for field in SIGNALS.values()}

    def guest_column(self):
        # The reference prints this column only as "Off /9 /8n1"; the spacing
        # after "On" is a guess.
        return f"{on_off(self.guest_on)} /{self.guest_baud} /{self.guest_bits}"


class Controller:
    def __init__(
        self,
        encoders,
        decoders,
        exit_closes=False,
        cr_prompt=True,
        blank_line=True,
        sendguest=True,
        guest_per_session=False,
        banner="welcome",
    ):
        self.exit_closes = exit_closes
        self.cr_prompt = cr_prompt
        self.blank_line = blank_line
        self.sendguest = sendguest
        self.guest_per_session = guest_per_session
        self.banner = banner
        self.sender = None
        self.encoders = {
            i: Endpoint("ENC", i, f"TX{i}") for i in range(1, encoders + 1)
        }
        self.decoders = {
            i: Endpoint("DEC", i, f"RX{i}") for i in range(1, decoders + 1)
        }
        for i, decoder in self.decoders.items():
            source = i if i in self.encoders else 0
            decoder.routes = {field: source for field in SIGNALS.values()}
        self.quiet = False
        self.sessions = set()
        # The one command line: its unparsed input and its state.
        self.buffer = b""
        self.pending_reset = False
        self.guest = None

    def guest_owner(self):
        """Whose guest mode it is: the command line's, or the sending client's."""
        if self.guest_per_session and self.sender:
            return self.sender
        return self

    def emit(self, data):
        """Sends command-line output to every client that is at the command line."""
        for session in self.sessions:
            if not (self.guest_per_session and session.guest):
                session.transport.write(data)

    def frame(self, reply):
        """A reply and the prompt after it; an empty reply is the prompt alone."""
        if not reply:
            return PROMPT
        body = reply + "\r\n"
        # A status block ends with an empty line of its own.
        if self.blank_line and not reply.endswith("\r\n"):
            body += "\r\n"
        return body.encode("latin-1") + PROMPT

    def from_port(self, kind, eid, data):
        """Bytes from the device on a port; they pass only in guest mode for it."""
        if self.guest_per_session:
            hearers = [s for s in self.sessions if s.guest == (kind, eid)]
            in_guest = bool(hearers)
        else:
            hearers = self.sessions
            in_guest = self.guest == (kind, eid)
        if not in_guest:
            log(f"PORT {kind} {eid:03d} -> {data!r} (dropped: not in guest mode)")
            return
        log(f"GUEST {kind} {eid:03d} -> {data!r}")
        data = data.replace(b"\xff", b"\xff\xff")
        for session in hearers:
            session.transport.write(data)

    def receive(self, data):
        """Input from any client: a command line, or in guest mode bytes for the port."""
        owner = self.guest_owner()
        while data:
            if owner.guest:
                kind, eid = owner.guest
                head, token, tail = data.partition(EXIT_TOKEN)
                if head and not self.quiet:
                    log(f"GUEST {kind} {eid:03d} <- {head!r}")
                if not token or self.quiet:
                    return
                owner.guest = None
                log(f"GUEST MODE left for {kind} {eid:03d}")
                self.emit(self.frame("[SUCCESS]Exit guest."))
                data = tail
                continue
            self.buffer += data
            data = b""
            while b"\r" in self.buffer:
                line, _, self.buffer = self.buffer.partition(b"\r")
                self.buffer = self.buffer.lstrip(b"\n")
                log(f"<- {line.decode('latin-1')}")
                if self.quiet:
                    continue
                reply = self.handle(line)
                if reply is not None:
                    self.emit(self.frame(reply))
                if owner.guest:
                    # Whatever followed the guest command is for the port.
                    data, self.buffer = self.buffer, b""
                    break

    def table(self, kind):
        return self.encoders if kind == "ENC" else self.decoders

    def status_block(self):
        lines = [
            RULE,
            "              X4UH-CB Status Info",
            "              FW Version: 1.10.03(L)",
            "",
            "Power\tIR\tBaud",
            "On \tOn \t57600 ",
            "",
            "ENC     Type            EDID    IP               NET/Sig",
        ]
        for eid in sorted(self.encoders):
            e = self.encoders[eid]
            lines.append(
                f"{eid:03d}     {e.type:<16}DF000   {pad_ip(e.ip):<17}{on_off(e.online)} /{on_off(e.signal)}"
            )
        lines += [
            "",
            "DEC     Type            From    IP               NET/HDMI  Res  Mode",
        ]
        for did in sorted(self.decoders):
            d = self.decoders[did]
            pair = f"{on_off(d.online)} /{on_off(d.hdmi)}"
            lines.append(
                f"{did:03d}     {d.type:<16}{d.routes['video']:03d}     {pad_ip(d.ip):<17}{pair:<10}"
                f"{d.resolution:02d}   {d.mode}"
            )
        lines += [
            "",
            "LAN     DHCP    IP              Gateway         SubnetMask",
            "01_POE  Off     169.254.008.100 169.254.008.001 255.255.000.000",
            "02_CTRL On      192.168.006.100 192.168.006.001 255.255.255.000",
            "        (static:192.168.006.100 192.168.006.001 255.255.255.000)",
            "",
            "Telnet  SSH     HTTPS   LAN01 MAC           LAN02 MAC",
            "0023    Off     Off     6C:DF:FB:00:CD:C6   6C:DF:FB:00:CD:F8",
            "",
            "Domain Name",
            "controller.local",
            RULE,
            "",
        ]
        return "\r\n".join(lines)

    def detail_block(self, kind, eid):
        e = self.table(kind)[eid]
        if kind == "ENC":
            rows = [
                "ID    Type            Net    Sig   Ver      EDID   Aud   MCast   Name",
                f"{eid:03d}   {e.type:<16}{on_off(e.online):<7}{on_off(e.signal):<6}1.10.02  DF000  "
                f"{e.audio:<6}On      {e.name}",
                "    >>Fix    Arc ",
                "             000 ",
                "    >>Sel    Arc ",
                "             000 ",
                "    >>SAC    SGEn/Br/Bit",
                f"      ARC    {e.guest_column()}",
            ]
            title = "Encoder"
        else:
            r = e.routes
            rows = [
                "ID    Type            Net    HPD   Ver      Mode   Res   Rotate  Name",
                f"{eid:03d}   {e.type:<16}{on_off(e.online):<7}{on_off(e.hdmi):<6}1.10.02  {e.mode:<7}"
                f"{e.resolution:02d}    0       {e.name}",
                "    >>Fix    Vid /Aud /IR  /Ser /USB /CEC   MCast Video Mute",
                f"             000 /000 /000 /000 /000 /000   On    {on_off(e.output):<6}{on_off(e.mute)}",
                "    >>Sel    Vid /Aud /IR  /Ser /USB /CEC ",
                f"             {r['video']:03d} /{r['audio']:03d} /{r['ir']:03d} /{r['serial']:03d} "
                f"/{r['usb']:03d} /{r['cec']:03d} ",
                "    >>SAC    OSP   SGEn/Br/Bit",
                f"      ARC    4     {e.guest_column()}",
            ]
            title = "Decoder"
        return "\r\n".join(
            [
                RULE,
                f"              X4UH-CB {title} Info",
                "              FW Version: 1.10.03",
                "",
            ]
            + rows
            + [
                "    >>Pin    IOVOL/IODIR/IODAT IRVOL RLY   PHY",
                "      (1)    12    Out   0     12    Open  Copper",
                "      (2)    12    Out   0           Open",
                "    >>IM     MAC",
                f"      Static {e.mac}",
                "    >>IP               GW               SM",
                f"      {pad_ip(e.ip)}  169.254.001.001  255.255.000.000",
                RULE,
                "",
            ]
        )

    def handle(self, line):
        """Returns the reply text before the prompt, or None for no reply at all."""
        # Stripped and put in capitals as bytes: as text, some bytes above 0x7F
        # are whitespace, and the capitals of others no longer fit in a byte.
        line = line.strip()
        cmd = line.upper().decode("latin-1")
        if cmd == "":
            return "" if self.cr_prompt else None
        if self.pending_reset:
            self.pending_reset = False
            if cmd == "NO":
                return "[SUCCESS]RESET process ignored."
            if cmd == "YES":
                # The reference gives a confirmed reset no reply, only that it
                # can end the session. Nothing here is reset.
                log("RESET confirmed: closing the sender's connection")
                if self.sender:
                    self.sender.transport.close()
                return None
            return "[ERROR]Error answer, RESET process ignored."
        if cmd == "EXITGUEST":
            if self.exit_closes and self.sender:
                log("EXITGUEST at a prompt: closing the sender's connection")
                self.sender.transport.close()
                return None
            return "[SUCCESS]Exit guest."
        if match(r"\S+", cmd).group() in ("?", "HELP"):
            return HELP
        if cmd in RESET_SCOPES:
            self.pending_reset = True
            return (
                f"Sure to RESET {RESET_SCOPES[cmd]} to default settings? "
                'Type "Yes" after next prompt to confirm...'
            )
        if cmd.startswith("TOV SET RESET "):
            return unknown("HELP")
        if cmd.startswith("TOV GET STATUS"):
            return self.status_block()
        # The reference says trailing text is ignored for TOV GET STATUS; that it
        # is ignored here as well is a guess.
        m = match(r"^TOV GET (ENC|DEC) (\d+) STATUS", cmd)
        if m:
            kind, eid = m.group(1), int(m.group(2))
            if eid not in self.table(kind):
                return f"[ERROR]{'Encoder' if kind == 'ENC' else 'Decoder'} {eid:03d} does not exist."
            return self.detail_block(kind, eid)
        # WALL, SEARCH and GPIO are queries the reference documents and this
        # emulator lacks, so they are not answered as words TOV GET does not know.
        m = match(r"^TOV GET (\S+)", cmd)
        if m and m.group(1) not in GET_OBJECTS:
            return unknown("GET")
        m = match(r"^TOV SET (ENC|DEC) (\d+) (.*)$", cmd)
        if m:
            typed = line.decode("latin-1")
            return self.set_endpoint(m.group(1), int(m.group(2)), m.group(3), typed)
        # The PRESET and NETWORK commands are not implemented, so a valid one
        # gets its family's error as well.
        m = match(r"^TOV SET (ENC|DEC|NETWORK)( |$)", cmd)
        if m:
            return unknown(m.group(1))
        m = match(r"^TOV SET GPIO (\d+) (LEVEL|DIR) (\w+)$", cmd)
        if m:
            port, keyword, value = int(m.group(1)), m.group(2), m.group(3)
            if port > 4:
                return "[ERROR]Param range error."
            if keyword == "LEVEL" and value in GPIO_LEVELS:
                return (
                    f"[SUCCESS]Set GPIO {port:02d} output level {GPIO_LEVELS[value]}."
                )
            if keyword == "DIR" and value in ("IN", "OUT"):
                return f"[SUCCESS]Set GPIO {port:02d} as {value.capitalize()} port."
        m = match(r"^TOV APPLY WALL (\d+) PRESET (\d+)$", cmd)
        if m:
            if not 1 <= int(m.group(1)) <= 9:
                return "[ERROR]Video wall index range: 1~9."
            return "[SUCCESS]Apply preset: NULL."
        return "[ERROR]Command not found."

    def set_endpoint(self, kind, eid, args, raw):
        endpoints = self.table(kind)
        noun = "encoder" if kind == "ENC" else "decoder"
        targets = sorted(endpoints) if eid == 0 else [eid]
        if eid != 0 and eid not in endpoints:
            return f"[ERROR]{noun.capitalize()} {eid:03d} does not exist."
        m = match(r"^SWITCH (\d+) (\w+)$", args)
        if kind == "DEC" and m:
            encoder, signal = int(m.group(1)), m.group(2)
            if signal != "ALL" and signal not in SIGNALS:
                return unknown("DEC")
            # Seen on a real X4UH-CB for RS232 alone; what ALL does there is
            # not known, so ALL still switches.
            guests = [t for t in targets if endpoints[t].guest_on]
            if signal == "RS232" and guests:
                return f"[ERROR]Decoder {guests[0]:03d} can not change source in guest mode."
            for t in targets:
                fields = SIGNALS.values() if signal == "ALL" else [SIGNALS[signal]]
                for field in fields:
                    endpoints[t].routes[field] = encoder
            word = "" if signal == "ALL" else SIGNALS[signal] + " "
            return f"[SUCCESS]Set decoder {eid:03d} {word}from encoder {encoder:03d}."
        m = match(r"^OUTPUT (ON|OFF)$", args)
        if kind == "DEC" and m:
            for t in targets:
                endpoints[t].output = m.group(1) == "ON"
            return f"[SUCCESS]Set decoder {eid:03d} output {m.group(1).lower()}."
        m = match(r"^OUTPUT MUTE (ON|OFF)$", args)
        if kind == "DEC" and m:
            for t in targets:
                endpoints[t].mute = m.group(1) == "ON"
            return f"[SUCCESS]Set decoder {eid:03d} output mute {m.group(1).lower()}."
        m = match(r"^OUTPUT OSD (ON|OFF)$", args)
        if kind == "DEC" and m:
            verb = "Show" if m.group(1) == "ON" else "Hide"
            return f"[SUCCESS]{verb} OSD on decoder {eid:03d}."
        m = match(r"^MODE (MX|VW)$", args)
        if kind == "DEC" and m:
            for t in targets:
                endpoints[t].mode = m.group(1)
            return f"[SUCCESS]Set decoder {eid:03d} to {'video wall' if m.group(1) == 'VW' else 'matrix'} mode."
        m = match(r"^OUTPUT RESOLUTION (\d+)$", args)
        if kind == "DEC" and m and int(m.group(1)) < len(RESOLUTIONS):
            code = int(m.group(1))
            for t in targets:
                endpoints[t].resolution = code
            return f"[SUCCESS]Set decoder {eid:03d} resolution to {RESOLUTIONS[code]}."
        m = match(r"^AUDIO INPUT (HDMI|ANA)$", args)
        if kind == "ENC" and m:
            for t in targets:
                endpoints[t].audio = m.group(1)
            return f"[SUCCESS]Set encoder {eid:03d} audio select {m.group(1)}."
        m = match(r"^EDID COPY (\d+)$", args)
        if kind == "ENC" and m:
            return f"[SUCCESS]Copy decoder {int(m.group(1)):03d} edid to encoder {eid:03d}."
        offline = [t for t in targets if not endpoints[t].online]
        m = match(r"^IR SEND (.+)$", args)
        if m:
            if offline:
                return f"[ERROR]{noun.capitalize()} {offline[0]:03d} is offline."
            words = m.group(1).split()
            log(
                f"IR -> {kind} {eid:03d}: {len(words)} words: {' '.join(words[:6])} ..."
            )
            return f"[SUCCESS]Send IR data to {noun} {eid:03d} done."
        m = match(r"^SENDGUEST (HEX|ASCII) (.+)$", args)
        if m and self.sendguest:
            # The message as it was typed, not in capitals.
            message = raw[-len(m.group(2)) :]
            if m.group(1) == "ASCII":
                data = message.encode("latin-1")
            else:
                # What the firmware makes of bad hex is not known; it is logged
                # as typed and answered like any other.
                try:
                    data = bytes.fromhex(message)
                except ValueError:
                    data = message.encode("latin-1")
            log(f"SERIAL -> {kind} {eid:03d}: {data!r}")
            return f"[SUCCESS]Set {noun} {eid:03d} serial guest message success."
        m = match(r"^CEC SEND (.+)$", args)
        if m:
            log(f"CEC -> {kind} {eid:03d}: {m.group(1)}")
            return f"[SUCCESS]Send CEC data to {noun} {eid:03d} done."
        m = match(r"^GUEST (ON|OFF) BR (\d) BIT (\w+)$", args)
        if m:
            baud, bits = int(m.group(2)), m.group(3).lower()
            for t in targets:
                endpoints[t].guest_on = m.group(1) == "ON"
                endpoints[t].guest_baud = baud
                endpoints[t].guest_bits = bits
            log(
                f"GUEST CONFIG {kind} {eid:03d}: {m.group(1)} {BAUD_RATES[baud]} {bits}"
            )
            return "[SUCCESS]Set serial guest mode config done."
        if args == "GUEST":
            if any(not endpoints[t].online for t in targets):
                return f"[ERROR]{noun.capitalize()} {eid:03d} is offline."
            self.guest_owner().guest = (kind, eid)
            log(f"GUEST MODE entered for {kind} {eid:03d}")
            return None
        if args == "REBOOT":
            return f"[SUCCESS]Set {noun} {eid:03d} reboot and apply all the new config."
        if args == "LED ON 90":
            return f"[SUCCESS]Set {'input' if kind == 'ENC' else 'output'} {eid:03d} LED 90 seconds auto off."
        m = match(r"^RELAY ([12]) (OPEN|CLOSE)$", args)
        if m:
            return f"[SUCCESS]Set {noun} {eid:03d} Relay {m.group(1)} {m.group(2).lower()}."
        m = match(r"^IO ([12]) OUT ([01])$", args)
        if m:
            return f"[SUCCESS]Set {noun} {eid:03d} IO {m.group(1)} output level {m.group(2)}."
        return unknown(kind)


class Session(asyncio.Protocol):
    """One Telnet client. All of them share the controller's one command line."""

    def __init__(self, controller):
        self.controller = controller
        self.pending = b""
        self.transport = None
        # The port this client is in guest mode for, with --guest-per-session.
        self.guest = None

    def connection_made(self, transport):
        self.transport = transport
        self.controller.sessions.add(self)
        log(f"connect {transport.get_extra_info('peername')}")
        if self.controller.banner == "none":
            return
        # A little option negotiation so the driver's Telnet filter has work to do.
        transport.write(bytes([IAC, WILL, 1, IAC, WILL, 3, IAC, DO, 24]))
        if self.controller.banner == "welcome":
            transport.write(b"\r\nWelcome to X4UH-CB\r\n")
        transport.write(PROMPT)

    def connection_lost(self, exc):
        self.controller.sessions.discard(self)
        if self.guest:
            kind, eid = self.guest
            log(f"GUEST MODE left for {kind} {eid:03d}: its client disconnected")
        log("disconnect")

    def data_received(self, data):
        self.controller.sender = self
        self.controller.receive(self.unframe(data))
        self.controller.sender = None

    def unframe(self, data):
        """Strips Telnet negotiation and un-doubles 0xFF, across split reads."""
        data = self.pending + data
        self.pending = b""
        out = bytearray()
        i = 0
        while i < len(data):
            if data[i] != IAC:
                out.append(data[i])
                i += 1
            elif i + 1 >= len(data):
                self.pending = data[i:]
                break
            elif data[i + 1] == IAC:
                out.append(IAC)
                i += 2
            elif 251 <= data[i + 1] <= 254:
                if i + 2 >= len(data):
                    self.pending = data[i:]
                    break
                i += 3
            else:
                i += 2
        return bytes(out)


async def console(controller):
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader()
    await loop.connect_read_pipe(
        lambda: asyncio.StreamReaderProtocol(reader), sys.stdin
    )
    while True:
        raw = await reader.readline()
        if not raw:
            return
        line = raw.decode().strip()
        if not line:
            continue
        words = line.split()
        try:
            verb = words[0].lower()
            if verb in ("offline", "online") and len(words) == 3:
                controller.table(words[1].upper())[int(words[2])].online = (
                    verb == "online"
                )
            elif verb == "signal":
                controller.encoders[int(words[2])].signal = words[3].lower() == "on"
            elif verb == "hdmi":
                controller.decoders[int(words[2])].hdmi = words[3].lower() == "on"
            elif verb == "route":
                controller.decoders[int(words[2])].routes["video"] = int(words[4])
            elif verb == "remove":
                del controller.table(words[1].upper())[int(words[2])]
            elif verb == "add":
                kind, eid = words[1].upper(), int(words[2])
                controller.table(kind)[eid] = Endpoint(
                    kind, eid, f"{'TX' if kind == 'ENC' else 'RX'}{eid}"
                )
            elif verb == "serial":
                kind, eid = words[1].upper(), int(words[2])
                data = (
                    line.split(None, 3)[3]
                    .encode()
                    .decode("unicode_escape")
                    .encode("latin-1")
                )
                controller.from_port(kind, eid, data)
            elif verb == "quiet":
                controller.quiet = words[1].lower() == "on"
            elif verb == "status":
                print(controller.status_block(), flush=True)
            else:
                print(__doc__, flush=True)
                continue
            log(f"ok: {line}")
        except (IndexError, KeyError, ValueError) as err:
            log(f"bad command '{line}': {err}")


async def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--port", type=int, default=2323)
    parser.add_argument("--encoders", type=int, default=4)
    parser.add_argument("--decoders", type=int, default=4)
    parser.add_argument(
        "--exit-closes",
        action="store_true",
        help="close the connection of a client that sends EXITGUEST at a normal prompt",
    )
    parser.add_argument(
        "--no-cr-prompt",
        action="store_true",
        help="print no prompt for an empty line",
    )
    parser.add_argument(
        "--no-blank-line",
        action="store_true",
        help="print no empty line between a one-line reply and the prompt",
    )
    parser.add_argument(
        "--no-sendguest",
        action="store_true",
        help="reject SENDGUEST as an unknown parameter, like firmware older than 1.10.03",
    )
    parser.add_argument(
        "--guest-per-session",
        action="store_true",
        help="put only the client that asks for it into guest mode, until it sends"
        " EXITGUEST or disconnects",
    )
    parser.add_argument(
        "--banner",
        choices=("welcome", "prompt", "none"),
        default="welcome",
        help="what a client is sent on connect: a welcome line and the prompt,"
        " the prompt alone, or nothing",
    )
    args = parser.parse_args()
    controller = Controller(
        args.encoders,
        args.decoders,
        exit_closes=args.exit_closes,
        cr_prompt=not args.no_cr_prompt,
        blank_line=not args.no_blank_line,
        sendguest=not args.no_sendguest,
        guest_per_session=args.guest_per_session,
        banner=args.banner,
    )
    server = await asyncio.get_running_loop().create_server(
        lambda: Session(controller), "0.0.0.0", args.port
    )
    log(
        f"ToVi emulator on port {args.port}: {args.encoders} encoders, {args.decoders} decoders"
    )
    async with server:
        await asyncio.gather(server.serve_forever(), console(controller))


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
