#!/usr/bin/env python3
"""OREI ToVi (X4UH-CB) controller emulator.

Serves the TOV command line over Telnet the way the FW 1.10.03 API reference
documents it, so the driver can run on a real Control4 controller without OREI
hardware: CR-terminated commands, [SUCCESS]/[ERROR] replies, column-padded status
blocks, a prompt with no trailing newline, silent GUEST entry, EXITGUEST, and the
RESET confirmation question. Routing and health are stateful, so routes the driver
makes show up in the next TOV GET STATUS, and endpoints can be taken offline.

It has ONE command line however many Telnet clients connect: every client's input
feeds the same parser, every client sees all of its output, and guest mode belongs
to the command line, not to the client that asked for it. While it lasts, whatever
any client sends goes out of the endpoint's RS-232 port, and closing a connection
does not end it; only EXITGUEST does. That is the model that reproduces a log from
a real X4UH-CB line for line; the API reference does not describe it.

Every command is logged, which is the point when testing pass-through: bind a real
Control4 IR or serial device driver to the driver's endpoint bindings and the log
shows exactly what reaches the controller (Pronto words, serial bytes).

test/tovi_fixtures.lua is the in-process emulator the unit tests use. It has the
same command line, plus options for what the firmware may do differently. Two of
them are here too: --exit-closes hangs up on a client that sends EXITGUEST at a
normal prompt, which is what a real X4UH-CB did to a driver that sent it on
connect, and --no-cr-prompt prints no prompt for an empty line.

Usage:
    python3 test/emulator/tovi_emulator.py [--port 2323] [--encoders 4] [--decoders 4]
        [--exit-closes] [--no-cr-prompt]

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


def pad_ip(ip):
    return ".".join(f"{int(octet):03d}" for octet in ip.split("."))


def on_off(value):
    return "On" if value else "Off"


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
        base = 10 if kind == "ENC" else 20
        self.ip = f"169.254.{base}.{eid}"
        self.mac = f"6C:DF:FB:00:{base:02X}:{eid:02X}"
        self.type = "X4UH-UC-ETX" if kind == "ENC" else "X4UH-KVM-ERX"
        self.routes = {field: 0 for field in SIGNALS.values()}


class Controller:
    def __init__(self, encoders, decoders, exit_closes=False, cr_prompt=True):
        self.exit_closes = exit_closes
        self.cr_prompt = cr_prompt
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
        self.guest_config = {}
        self.quiet = False
        self.sessions = set()
        # The one command line: its unparsed input and its state.
        self.buffer = b""
        self.pending_reset = False
        self.guest = None

    def emit(self, data, from_port=False):
        """Sends command-line output (or bytes from a port) to every client."""
        if from_port:
            data = data.replace(b"\xff", b"\xff\xff")
        for session in self.sessions:
            session.transport.write(data)

    def from_port(self, kind, eid, data):
        """Bytes from the device on a port; they pass only in guest mode for it."""
        if self.guest != (kind, eid):
            log(f"PORT {kind} {eid:03d} -> {data!r} (dropped: not in guest mode)")
            return
        log(f"GUEST {kind} {eid:03d} -> {data!r}")
        self.emit(data, from_port=True)

    def receive(self, data):
        """Input from any client: a command line, or in guest mode bytes for the port."""
        while data:
            if self.guest:
                kind, eid = self.guest
                head, token, tail = data.partition(EXIT_TOKEN)
                if head and not self.quiet:
                    log(f"GUEST {kind} {eid:03d} <- {head!r}")
                if not token or self.quiet:
                    return
                self.guest = None
                log(f"GUEST MODE left for {kind} {eid:03d}")
                self.emit(b"[SUCCESS]Exit guest.\r\n" + PROMPT)
                data = tail
                continue
            self.buffer += data
            data = b""
            while b"\r" in self.buffer:
                line, _, self.buffer = self.buffer.partition(b"\r")
                self.buffer = self.buffer.lstrip(b"\n")
                text = line.decode("latin-1")
                log(f"<- {text}")
                if self.quiet:
                    continue
                reply = self.handle(text)
                if reply is not None:
                    body = (reply + "\r\n") if reply else ""
                    self.emit(body.encode("latin-1") + PROMPT)
                if self.guest:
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
                f"{eid:03d}   {e.type:<16}{on_off(e.online):<7}{on_off(e.signal):<6}1.10.02  DF000  HDMI  On      {e.name}",
                "    >>Fix    Arc ",
                "             000 ",
                "    >>Sel    Arc ",
                "             000 ",
                "    >>SAC    SGEn/Br/Bit",
                "      ARC    Off /9 /8n1",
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
                "      ARC    4     Off /9 /8n1",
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
        cmd = line.strip().upper()
        if cmd == "":
            return "" if self.cr_prompt else None
        if self.pending_reset:
            self.pending_reset = False
            return (
                "[SUCCESS]RESET process ignored."
                if cmd == "NO"
                else "[ERROR]Error answer, RESET process ignored."
            )
        if cmd == "EXITGUEST":
            if self.exit_closes and self.sender:
                log("EXITGUEST at a prompt: closing the sender's connection")
                self.sender.transport.close()
                return None
            return "[SUCCESS]Exit guest."
        if cmd in ("?", "HELP"):
            return "/*Help And Status Commands*/\r\n?/HELP: Print help information.\r\nTOV GET STATUS: Get all status."
        if cmd.startswith("TOV SET RESET"):
            self.pending_reset = True
            return 'Sure to RESET system to default settings? Type "Yes" after next prompt to confirm...'
        if cmd.startswith("TOV GET STATUS"):
            return self.status_block()
        m = re.match(r"^TOV GET (ENC|DEC) (\d+) STATUS$", cmd)
        if m:
            kind, eid = m.group(1), int(m.group(2))
            if eid not in self.table(kind):
                return f"[ERROR]{'Encoder' if kind == 'ENC' else 'Decoder'} {eid:03d} does not exist."
            return self.detail_block(kind, eid)
        m = re.match(r"^TOV SET (ENC|DEC) (\d+) (.*)$", cmd)
        if m:
            return self.set_endpoint(
                m.group(1), int(m.group(2)), m.group(3), line
            )
        if cmd.startswith("TOV SET GPIO") or cmd.startswith("TOV APPLY WALL"):
            return "[SUCCESS]Done."
        return "[ERROR]Command not found."

    def set_endpoint(self, kind, eid, args, raw):
        endpoints = self.table(kind)
        noun = "encoder" if kind == "ENC" else "decoder"
        targets = list(endpoints) if eid == 0 else [eid]
        if eid != 0 and eid not in endpoints:
            return f"[ERROR]{noun.capitalize()} {eid:03d} does not exist."
        m = re.match(r"^SWITCH (\d+) (\w+)$", args)
        if kind == "DEC" and m:
            encoder, signal = int(m.group(1)), m.group(2)
            if signal != "ALL" and signal not in SIGNALS:
                return '[ERROR]DEC unknow param. Type "HELP" for more reference.'
            for t in targets:
                fields = SIGNALS.values() if signal == "ALL" else [SIGNALS[signal]]
                for field in fields:
                    endpoints[t].routes[field] = encoder
            word = "" if signal == "ALL" else SIGNALS[signal] + " "
            return f"[SUCCESS]Set decoder {eid:03d} {word}from encoder {encoder:03d}."
        m = re.match(r"^OUTPUT (ON|OFF)$", args)
        if kind == "DEC" and m:
            for t in targets:
                endpoints[t].output = m.group(1) == "ON"
            return f"[SUCCESS]Set decoder {eid:03d} output {m.group(1).lower()}."
        m = re.match(r"^OUTPUT MUTE (ON|OFF)$", args)
        if kind == "DEC" and m:
            for t in targets:
                endpoints[t].mute = m.group(1) == "ON"
            return f"[SUCCESS]Set decoder {eid:03d} output mute {m.group(1).lower()}."
        m = re.match(r"^MODE (MX|VW)$", args)
        if kind == "DEC" and m:
            for t in targets:
                endpoints[t].mode = m.group(1)
            return f"[SUCCESS]Set decoder {eid:03d} to {'video wall' if m.group(1) == 'VW' else 'matrix'} mode."
        m = re.match(r"^OUTPUT RESOLUTION (\d+)$", args)
        if kind == "DEC" and m:
            for t in targets:
                endpoints[t].resolution = int(m.group(1))
            return f"[SUCCESS]Set decoder {eid:03d} resolution."
        offline = [t for t in targets if not endpoints[t].online]
        m = re.match(r"^IR SEND (.+)$", args)
        if m:
            if offline:
                return f"[ERROR]{noun.capitalize()} {offline[0]:03d} is offline."
            words = m.group(1).split()
            log(
                f"IR -> {kind} {eid:03d}: {len(words)} words: {' '.join(words[:6])} ..."
            )
            return f"[SUCCESS]Send IR data to {noun} {eid:03d} done."
        m = re.match(r"^SENDGUEST (HEX|ASCII) (.+)$", args)
        if m:
            payload = raw.split(None, 5)[5] if m.group(1) == "ASCII" else m.group(2)
            if m.group(1) == "HEX":
                data = bytes.fromhex(payload.replace(" ", ""))
            else:
                data = payload.encode()
            log(f"SERIAL -> {kind} {eid:03d}: {data!r}")
            return f"[SUCCESS]Set {noun} {eid:03d} serial guest message success."
        m = re.match(r"^CEC SEND (.+)$", args)
        if m:
            log(f"CEC -> {kind} {eid:03d}: {m.group(1)}")
            return f"[SUCCESS]Send CEC data to {noun} {eid:03d} done."
        m = re.match(r"^GUEST (ON|OFF) BR (\d) BIT (\w+)$", args)
        if m:
            self.guest_config[(kind, eid)] = (
                BAUD_RATES[int(m.group(2))],
                m.group(3).lower(),
            )
            log(f"GUEST CONFIG {kind} {eid:03d}: {self.guest_config[(kind, eid)]}")
            return "[SUCCESS]Set serial guest mode config done."
        if args == "GUEST":
            if any(not endpoints[t].online for t in targets):
                return f"[ERROR]{noun.capitalize()} {eid:03d} is offline."
            self.guest = (kind, eid)
            log(f"GUEST MODE entered for {kind} {eid:03d}")
            return None
        if args == "REBOOT":
            return f"[SUCCESS]Set {noun} {eid:03d} reboot and apply all the new config."
        if args == "LED ON 90":
            return f"[SUCCESS]Set {'input' if kind == 'ENC' else 'output'} {eid:03d} LED 90 seconds auto off."
        if re.match(
            r"^(RELAY \d (OPEN|CLOSE)|IO \d OUT \d|OUTPUT OSD (ON|OFF)|EDID COPY \d+|AUDIO INPUT \w+)$",
            args,
        ):
            return "[SUCCESS]Done."
        return f'[ERROR]{kind} unknow param. Type "HELP" for more reference.'


class Session(asyncio.Protocol):
    """One Telnet client. All of them share the controller's one command line."""

    def __init__(self, controller):
        self.controller = controller
        self.pending = b""
        self.transport = None

    def connection_made(self, transport):
        self.transport = transport
        self.controller.sessions.add(self)
        log(f"connect {transport.get_extra_info('peername')}")
        # A little option negotiation so the driver's Telnet filter has work to do.
        transport.write(bytes([IAC, WILL, 1, IAC, WILL, 3, IAC, DO, 24]))
        transport.write(b"\r\nWelcome to X4UH-CB\r\n" + PROMPT)

    def connection_lost(self, exc):
        self.controller.sessions.discard(self)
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
    args = parser.parse_args()
    controller = Controller(
        args.encoders, args.decoders, args.exit_closes, not args.no_cr_prompt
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
