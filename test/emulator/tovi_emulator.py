#!/usr/bin/env python3
"""OREI ToVi (X4UH-CB) controller emulator.

Serves the TOV command line over Telnet the way an X4UH-CB on firmware 1.10.03
does, so the driver can run on a real Control4 controller without OREI hardware.
What a real controller was seen to send is reproduced byte for byte: the Telnet
options and the greeting on connect, the echo of whatever is typed at the prompt,
CR-terminated commands, [SUCCESS]/[ERROR] replies with an empty line after them,
the status blocks with their column padding and their stray bare line feeds, a
prompt with no trailing newline, and guest mode. One on 1.10.01 answers the same
but for SENDGUEST, which it does not know. Where neither has been seen, the
vendor's API reference is followed: the RESET confirmation questions and the
replies to a few SET commands. Routing, health and the settings the status blocks print are stateful,
so what the driver sets shows up in the next status query, and endpoints can be
taken offline.

As on a controller: a tab separates words like a space and is left out of the echo;
a line holds 1999 bytes, and what is typed past them is dropped unechoed; an
endpoint told to REBOOT goes offline 12 s later and is back 44 s after the
command, with the signal or display it had still listed; an offline endpoint
refuses everything but OUTPUT ON and OFF, and a decoder video-wall mode unless it
is assigned to a wall; a decoder in a wall follows the wall's source and refuses
every route; a command for id 000 prints a refusal for each endpoint
that gives one and then a success for the others; an endpoint refuses guest mode
for 0.2 s after GUEST ON or OFF (a second on 1.10.01), while it restarts its guest
listener; a new output resolution shows in the status
blocks a second after the reply; the source of an encoder that is sent EDID COPY
drops its signal 5 s later, for 6 s, to read the new EDID; an IR SEND line longer
than 1984 characters is refused half a second late; and words after a complete
SWITCH, OUTPUT, MODE, LED ON or AUDIO INPUT are ignored. No other SET command was
sent with extra words, and those are refused here.

It has ONE command line however many Telnet clients connect. Every client sees
all of its output, the echo of what another client types included. Input is kept
per client: a line half typed on one connection is not joined to another's, and
finished lines run one after another. Guest mode belongs to the command line, not
to the client that asked for it. While it lasts nothing is echoed, whatever any
client sends goes out of the endpoint's RS-232 port, a client that connects gets
the greeting and then no answers, and closing a connection does not end it. Only
EXITGUEST does: anywhere in what one client sends, in any letter case, with no
terminator, even split across two writes. It is answered with a verdict and no
prompt; --prompt-after-exit prints an empty line and a prompt after it. The API
reference instead says guest mode belongs to the session that asked for it, and
--guest-per-session does that: only that client's input goes to the port, only
it sees what the port sends, the other clients keep the command line, and guest
mode also ends when that client disconnects.

A controller whose network was down lists every endpoint offline for a while once
it is back, though none of them went anywhere. `network off` on the console drops
every client and turns new ones away, and `network on` lets them in again, with
the endpoints offline for --network-return seconds (10 unless it says otherwise).
On 1.10.01 they were still offline 5 s after the controller answered again, and
online at 15 s.

At a normal prompt EXITGUEST is not harmless: the controller prints an empty
line and a prompt and closes that client's connection. --exit-succeeds answers
[SUCCESS]Exit guest. and keeps the connection, as the API reference has it.

The greeting is the one a real X4UH-CB sends. --banner prompt sends the prompt
alone and --banner none sends nothing at all.

The other flags are for what the API reference or other firmware has
differently: --no-echo echoes nothing, and prints no empty line in front of a
block; --echo-fragments sends the echo a few characters at a time, the last of
them in one write with the reply, as it arrives from a real controller;
--reference-wording answers a word TOV GET does not know with [ERROR]GET unknow
param. and writes usb in small letters; --no-cr-prompt prints no prompt for an
empty line; --no-blank-line prints the prompt straight after a one-line reply;
and --no-sendguest rejects SENDGUEST the way firmware older than 1.10.03 does.
--firmware 1.10.01 prints that version where 1.10.03 is printed and rejects
SENDGUEST. An IR code of more than 16 burst pairs takes 3 s, and holds every
client up for them, unless --long-ir-delay says otherwise. SENDGUEST takes 200
characters of message, which for HEX is 67 bytes with a space between them.

A port can have a device on it that answers what leaves the port 20 ms later:
--device-echo puts one on every port that sends back what it receives, as a
port with TX wired to RX would, and `device dec 2 ...` on the console sets one
port's. What a device sends reaches a client only in guest mode for that port;
at a normal prompt it is dropped, as on a controller.

Every command is logged, which is the point when testing pass-through: bind a real
Control4 IR or serial device driver to the driver's endpoint bindings and the log
shows exactly what reaches the controller (Pronto words, serial bytes).

test/tovi_fixtures.lua is the in-process emulator the unit tests use. It has the
same command line, and more options for what the firmware may do differently.

Usage:
    python3 test/emulator/tovi_emulator.py [--port 2323] [--encoders 4] [--decoders 4]
        [--exit-succeeds] [--prompt-after-exit] [--no-echo] [--echo-fragments]
        [--reference-wording] [--no-cr-prompt] [--no-blank-line] [--no-sendguest]
        [--guest-per-session] [--banner welcome|prompt|none] [--device-echo]
        [--long-ir-delay SECONDS] [--network-return SECONDS]
        [--firmware 1.10.03|1.10.01]

While it runs, type on stdin:
    offline dec 2 | online dec 2 | signal enc 1 off | hdmi dec 1 off
    network off | network on     (the controller's own network goes down, and comes back)
    route dec 1 enc 3            (a switch made "elsewhere", e.g. the web GUI: the decoder's
                                  whole route, which TOV GET STATUS prints in its From column;
                                  route dec 1 enc 3 video switches that signal alone)
    guestport dec 2 off          (TOV SET DEC 002 GUEST is refused although the port is set
                                  GUEST ON, as a real controller refused one it could not
                                  connect to; guestport dec 2 on lets it in again)
    serial dec 1 VOL 22\\r        (bytes from the device on an endpoint's RS-232 port)
    device dec 1 echo            (the device on that port answers what leaves it with the same
                                  bytes; device dec 1 reply OK\\r answers anything with those
                                  bytes, and device dec 1 off takes it away)
    wall dec 2 1                 (assigns the decoder to video wall 1, so MODE VW and APPLY WALL 01
                                  take; wall dec 2 off takes it out again)
    remove enc 4 | add enc 4 | status | quiet on|off (stop answering) | help
"""

import argparse
import asyncio
import collections
import pathlib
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
# What a controller's reply to a switch calls each signal, and the reference's.
SIGNAL_WORDS = {
    "VIDEO": "video",
    "AUDIO": "audio",
    "IR": "IR",
    "RS232": "RS232",
    "USB": "USB",
    "CEC": "CEC",
}
REFERENCE_WORDS = {**SIGNALS, "USB": "usb"}
IAC, DONT, DO, WILL = 255, 254, 253, 251
# WILL SUPPRESS-GO-AHEAD, WILL ECHO, DONT ECHO, DO BINARY.
TELNET_OPTIONS = bytes([IAC, WILL, 3, IAC, WILL, 1, IAC, DONT, 1, IAC, DO, 0])
FIRMWARES = ("1.10.03", "1.10.01")
# What is typed past this many bytes on one line is dropped.
LINE_LIMIT = 1999
# An IR SEND line longer than this is refused.
IR_LINE_LIMIT = 1984
EXIT_TOKEN = b"EXITGUEST"
EXIT_VERDICT = b"\r\n[SUCCESS]Exit guest.\r\n"
HELP_FILE = (
    pathlib.Path(__file__).resolve().parent.parent
    / "fixtures"
    / "hardware"
    / "help.txt"
)
SHORT_HELP = (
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
# How much of what was typed each of the first writes of a fragmented echo
# carries, and how long passes between two writes.
ECHO_FRAGMENTS = (6, 1, 3)
FRAGMENT_GAP = 0.02
GAP = object()

# A controller on 1.10.01 named Bypass, 1080p@50Hz (01) and 1920x1200@60Hz (13);
# the others follow their pattern. "Show" and "close" are the reference's.
RESOLUTIONS = [
    "Bypass",
    "1080p@50Hz",
    "1080p@60Hz",
    "720p@50Hz",
    "720p@60Hz",
    "2160p@24Hz",
    "2160p@30Hz",
    "2160p@50Hz",
    "2160p@60Hz",
    "1280x1024@60Hz",
    "1360x768@60Hz",
    "1440x900@60Hz",
    "1680x1050@60Hz",
    "1920x1200@60Hz",
]
AUDIO_WORDS = {"ANA": "analog", "HDMI": "hdmi"}
# The seconds after REBOOT an endpoint goes offline, and comes back.
REBOOT_OFFLINE, REBOOT_ONLINE = 12, 44
# The seconds after EDID COPY the encoder's source drops its signal, and has it
# back. One still had it at 3 s, had dropped it at 6.5 s, and had it again at 16 s.
EDID_SIGNAL_OFF, EDID_SIGNAL_ON = 5, 11
# How long after GUEST ON or OFF an endpoint's guest listener is down, on each
# controller firmware.
GUEST_LISTENER_DOWN = {"1.10.03": 0.2, "1.10.01": 1}
# How long a controller takes over an IR code of more than 16 burst pairs.
LONG_IR_DELAY = 3
# The longest SENDGUEST message, in characters: for HEX, those of its digits and spaces.
SENDGUEST_LIMIT = 200
GPIO_LEVELS = {"LOW": 0, "HIGH": 1}


def enable_first(kind, eid, words):
    """The refusal of guest mode, and of SENDGUEST, for a port that is not set GUEST ON."""
    noun = "encoder" if kind == "ENC" else "decoder"
    return (
        f"[ERROR]Enable {noun} {eid:03d} serial guest mode first by "
        f'"SET {kind} [{kind.lower()}] {words} BR [br] BIT [bit]".'
    )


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


def greeting(firmware):
    return (
        f"\r\n{RULE}\r\n"
        "Welcome To X4UH-CB Terminal Control System\r\n"
        f"FW Version: {firmware}\r\n"
        'Type "HELP" For More Information\r\n'
        f"{RULE}\r\n"
    ).encode("latin-1")


def later(delay, callback, *args):
    asyncio.get_running_loop().call_later(delay, callback, *args)


def block(title, rows, firmware="1.10.03"):
    """A status block: a title and rows between two rules, with its empty lines."""
    head = ["", RULE, f"              {title}", f"              FW Version: {firmware}"]
    return "\r\n".join(head + [""] + rows + [RULE, "", ""])


def load_help():
    """The HELP reply: the stored command list, or three lines of it without the file."""
    try:
        text = HELP_FILE.read_bytes().decode("latin-1")
    except OSError:
        return SHORT_HELP
    lines = re.split(r"\r?\n", text)
    rules = [i for i, line in enumerate(lines) if line == RULE]
    if len(rules) > 1:
        return "\r\n".join([""] + lines[rules[0] : rules[-1] + 1] + ["", ""])
    return block("X4UH-CB Help Information", [line for line in lines if line])


class Endpoint:
    def __init__(self, kind, eid, name):
        self.kind = kind
        self.id = eid
        self.name = name
        self.online = True
        self.signal = True
        self.hdmi = True
        self.mode = "MX"
        # The video wall a decoder is assigned to, or None.
        self.wall = None
        self.resolution = 0
        self.output = True
        self.mute = False
        self.audio = "HDMI"
        # An encoder's EDID: DF and a default's number, or CP and the decoder it was copied from.
        self.edid = "DF000"
        # When that copy was made, for the signal its source then drops (time.monotonic()).
        self.edid_copied_at = None
        self.guest_on = False
        self.guest_baud = 9
        self.guest_bits = "8n1"
        # True for a port set GUEST ON that guest mode still cannot be entered for.
        self.guest_port_down = False
        # When its guest listener is back after new guest settings (time.monotonic()).
        self.listener_back_at = 0
        # What is on its RS-232 port: None, "echo", or the bytes it answers with.
        self.device = None
        base = 10 if kind == "ENC" else 20
        self.ip = f"169.254.{base}.{eid}"
        self.mac = f"6C:DF:FB:00:{base}:{eid:02X}"
        self.type = "X4UH-UC-ETX" if kind == "ENC" else "X4UH-KVM-ERX"
        # A decoder routes as an X4UH-CB on firmware 1.10.01 did: each signal from
        # its pin (the >>Fix row), or from the whole route (the From column of TOV
        # GET STATUS) where it has none. routes is the >>Sel row.
        self.route = 0
        self.fixed = {field: 0 for field in SIGNALS.values()}
        self.routes = {field: 0 for field in SIGNALS.values()}

    def switch(self, encoder, signal):
        """Pins a signal to an encoder, unpins it for 0, or sets the whole route for ALL."""
        if signal == "ALL":
            self.route = encoder
            for field, pin in self.fixed.items():
                if not pin:
                    self.routes[field] = encoder
        else:
            field = SIGNALS[signal]
            self.fixed[field] = encoder
            self.routes[field] = encoder or self.route

    def join_wall(self):
        """Puts a decoder in video-wall mode, where every signal follows the wall's source."""
        self.mode = "VW"
        self.route = 1
        self.routes = dict.fromkeys(self.routes, 1)

    def has_signal(self):
        """Whether an encoder has a signal, which its source drops to read a copied EDID."""
        if self.edid_copied_at is None:
            return self.signal
        since = time.monotonic() - self.edid_copied_at
        return self.signal and not EDID_SIGNAL_OFF <= since < EDID_SIGNAL_ON

    def guest_column(self):
        return f"{on_off(self.guest_on):<4}/{self.guest_baud} /{self.guest_bits}"


class Controller:
    def __init__(
        self,
        encoders,
        decoders,
        exit_succeeds=False,
        prompt_after_exit=False,
        echo=True,
        echo_fragments=False,
        reference_wording=False,
        cr_prompt=True,
        blank_line=True,
        sendguest=True,
        guest_per_session=False,
        banner="welcome",
        device_echo=False,
        long_ir_delay=LONG_IR_DELAY,
        network_return=10,
        firmware="1.10.03",
    ):
        self.firmware = firmware
        self.exit_succeeds = exit_succeeds
        self.prompt_after_exit = prompt_after_exit
        self.echo = echo
        self.echo_fragments = echo_fragments
        self.reference_wording = reference_wording
        self.cr_prompt = cr_prompt
        self.blank_line = blank_line
        self.sendguest = sendguest and firmware != "1.10.01"
        self.listener_down = GUEST_LISTENER_DOWN[firmware]
        self.guest_per_session = guest_per_session
        self.banner = banner
        self.long_ir_delay = long_ir_delay
        # Whether the controller is on the network, and when it has found its
        # endpoints again after coming back (time.monotonic()).
        self.network = True
        self.network_return = network_return
        self.endpoints_back_at = 0
        # While a long IR code is being answered the command line takes in
        # nothing: what arrives, and new clients' greetings, wait here.
        self.busy = False
        self.backlog = collections.deque()
        self.hold = 0
        self.help = load_help()
        self.encoders = {
            i: Endpoint("ENC", i, f"TX{i}") for i in range(1, encoders + 1)
        }
        self.decoders = {
            i: Endpoint("DEC", i, f"RX{i}") for i in range(1, decoders + 1)
        }
        for i, decoder in self.decoders.items():
            decoder.switch(i if i in self.encoders else 0, "ALL")
        if device_echo:
            for endpoint in [*self.encoders.values(), *self.decoders.values()]:
                endpoint.device = "echo"
        # Only inputs that read 1 have been seen. An input's Set column prints
        # "-", and an output's the level it was last set to.
        self.gpio = {
            port: {"direction": "In", "level": 1, "input": 1} for port in range(1, 5)
        }
        self.quiet = False
        self.sessions = set()
        # The one command line's state. What is typed is kept by each client.
        self.pending_reset = False
        self.guest = None

    def emit(self, data, pause=False, to=None):
        """Queues command-line output for every client that is at the command line."""
        for session in self.sessions if to is None else self.sessions & to:
            if data and not (self.guest_per_session and session.guest):
                session.send(data)
                if pause:
                    session.pause()

    def flush(self):
        for session in list(self.sessions):
            session.flush()

    def echo_typed(self, typed):
        """Echoes what a client typed, to every client, before the line is finished."""
        if not self.echo:
            return
        typed = typed.replace(b"\t", b"")
        for size in ECHO_FRAGMENTS if self.echo_fragments else ():
            if len(typed) <= size:
                break
            self.emit(typed[:size].replace(b"\xff", b"\xff\xff"), pause=True)
            typed = typed[size:]
        self.emit(typed.replace(b"\xff", b"\xff\xff"))

    def frame(self, reply):
        """What follows the echo of a line: its reply, an empty line, and the prompt."""
        if reply.endswith(f"{RULE}\r\n\r\n"):
            # A block has its own empty lines. The one in front of it is there
            # to follow an echo.
            if not self.echo and reply.startswith("\r\n"):
                reply = reply[2:]
        elif reply and not reply.endswith("\r\n"):
            reply += "\r\n\r\n" if self.blank_line else "\r\n"
        return reply.encode("latin-1") + PROMPT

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
            session.send(data)
        self.flush()

    def to_device(self, kind, eid, data):
        """Hands bytes that left a port to the device on it, which answers 20 ms later."""
        endpoint = self.table(kind).get(eid)
        device = endpoint.device if endpoint else None
        if not device or not data:
            return
        answer = data if device == "echo" else device
        asyncio.get_running_loop().call_later(0.02, self.from_port, kind, eid, answer)

    def receive(self, session, data):
        """Input from one client: typing at the prompt, or in guest mode bytes for the port."""
        if self.busy:
            self.backlog.append((session, data))
            return
        owner = session if self.guest_per_session else self
        while data and not session.closing:
            if owner.guest:
                data = self.to_port(owner, session, data)
                continue
            session.exit_tail = b""
            typed, cr, data = data.partition(b"\r")
            # CR LF ends one line, not two: a LF at the prompt counts for nothing.
            typed = typed.replace(b"\n", b"")
            typed = typed[: max(LINE_LIMIT - len(session.line), 0)]
            session.line += typed
            if not self.quiet:
                self.echo_typed(typed)
            if not cr:
                break
            line, session.line = session.line, b""
            log(f"<- {line.decode('latin-1')}")
            if self.quiet:
                continue
            if self.echo:
                self.emit(b"\r\n")
            reply = self.handle(line, session)
            if self.hold:
                delay, self.hold = self.hold, 0
                self.busy = True
                if data:
                    self.backlog.append((session, data))
                # The answer goes to the clients there when the code was sent.
                audience = set(self.sessions)
                asyncio.get_running_loop().call_later(
                    delay, self.release, reply, audience
                )
                break
            if reply is not None:
                self.emit(self.frame(reply))
            if session.closing:
                session.hang_up()
        self.flush()

    def release(self, reply, audience):
        """Answers the command that held the command line, then takes in what waited."""
        self.emit(self.frame(reply), to=audience)
        self.busy = False
        self.flush()
        while self.backlog and not self.busy:
            session, data = self.backlog.popleft()
            if session not in self.sessions:
                continue
            if data is None:
                session.greet()
            else:
                self.receive(session, data)

    def to_port(self, owner, session, data):
        """Sends guest-mode bytes to the port. Returns what follows an EXITGUEST in them."""
        if self.quiet:
            return b""
        kind, eid = owner.guest
        held = session.exit_tail
        at = (held + data).upper().find(EXIT_TOKEN)
        if at < 0:
            session.exit_tail = (held + data)[1 - len(EXIT_TOKEN) :]
            log(f"GUEST {kind} {eid:03d} <- {data!r}")
            self.to_device(kind, eid, data)
            return b""
        head = data[: max(at - len(held), 0)]
        if head:
            log(f"GUEST {kind} {eid:03d} <- {head!r}")
            self.to_device(kind, eid, head)
        session.exit_tail = b""
        owner.guest = None
        token = data[max(at - len(held), 0) : at + len(EXIT_TOKEN) - len(held)]
        log(f"GUEST {kind} {eid:03d} <- {token!r}")
        self.to_device(kind, eid, token)
        log(f"GUEST MODE left for {kind} {eid:03d}")
        if self.prompt_after_exit:
            self.emit(self.frame("[SUCCESS]Exit guest."))
        else:
            self.emit(EXIT_VERDICT)
        return data[at + len(EXIT_TOKEN) - len(held) :]

    def table(self, kind):
        return self.encoders if kind == "ENC" else self.decoders

    def block(self, title, rows):
        return block(title, rows, self.firmware)

    def reboot(self, endpoint):
        """Takes a rebooting endpoint offline, and back, as long after REBOOT as a controller did."""
        later(REBOOT_OFFLINE, self.set_online, endpoint, False)
        later(REBOOT_ONLINE, self.set_online, endpoint, True)

    def set_online(self, endpoint, online):
        if self.table(endpoint.kind).get(endpoint.id) is endpoint:
            endpoint.online = online
            log(
                f"{endpoint.kind} {endpoint.id:03d} {'online' if online else 'offline'}"
            )

    def set_network(self, up):
        """Takes the controller off the network, or puts it back with its endpoints yet to be found."""
        self.network = up
        if up:
            self.endpoints_back_at = time.monotonic() + self.network_return
        else:
            for session in list(self.sessions):
                session.transport.abort()

    def reaches(self, endpoint):
        return endpoint.online and time.monotonic() >= self.endpoints_back_at

    def gpio_row(self, port):
        gpio = self.gpio[port]
        level = gpio["level"] if gpio["direction"] == "Out" else "-"
        return f"{port:02d}     {gpio['direction']:<7}{level!s:<6}{gpio['input']}"

    def status_block(self):
        rows = [
            "Power\tIR\tBaud",
            "On \tOn \t57600 ",
            # The firmware ends this row with a bare LF where the empty line goes.
            "\nENC     Type            EDID    IP               NET/Sig",
        ]
        for eid in sorted(self.encoders):
            e = self.encoders[eid]
            rows.append(
                f"{eid:03d}     {e.type:<16}{e.edid:<8}{pad_ip(e.ip):<17}"
                f"{on_off(self.reaches(e)):<3}/{on_off(e.has_signal()):<3}"
            )
        rows += [
            "",
            "DEC     Type            From    IP               NET/HDMI  Res  Mode",
        ]
        for did in sorted(self.decoders):
            d = self.decoders[did]
            pair = f"{on_off(self.reaches(d)):<3}/{on_off(d.hdmi)}"
            rows.append(
                f"{did:03d}     {d.type:<16}{d.route:03d}     {pad_ip(d.ip):<17}{pair:<10}"
                f"{d.resolution:02d}   {d.mode}{f'{d.wall:02d}' if d.mode == 'VW' and d.wall else ''}"
            )
        rows += [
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
        ]
        return block("X4UH-CB Status Info", rows, f"{self.firmware}(L)")

    def wall_rows(self, wall):
        """What TOV GET WALL prints: each wall is the decoders assigned to it, in one row,
        with the one preset a new wall has, encoder 1 across them. Wall 0 is every wall."""
        rows = []
        for number in range(1, 10):
            ids = sorted(i for i, d in self.decoders.items() if d.wall == number)
            if ids and wall in (0, number):
                rows += [
                    "VW  Col    Row    CfgSel  Name",
                    f"{number:02d}  {len(ids):02d}     01     01      NULL",
                    "    OutID",
                    "    " + " ".join(f"{i:03d}" for i in ids),
                    "    Cfg    Name",
                    "    01     Preset 1",
                    "           Class  From    Screen",
                    "           A      001     "
                    + " ".join(f"H{n:02d}V01" for n in range(1, len(ids) + 1)),
                ]
        return rows or ["No Video Wall"]

    def detail_rows(self, kind, eid):
        e = self.table(kind)[eid]
        if kind == "ENC":
            rows = [
                "ID    Type            Net    Sig   Ver      EDID   Aud   MCast   Name",
                f"{eid:03d}   {e.type:<16}{on_off(self.reaches(e)):<7}{on_off(e.has_signal()):<6}1.10.02  {e.edid:<7}"
                f"{e.audio:<6}On      {e.name}",
                "    >>Fix    Arc ",
                "             000 ",
                "    >>Sel    Arc ",
                "             000 ",
                "    >>SAC    SGEn/Br/Bit",
                f"      ARC    {e.guest_column()}",
            ]
        else:
            f, r = e.fixed, e.routes
            rows = [
                "ID    Type            Net    HPD   Ver      Mode   Res   Rotate  Name",
                f"{eid:03d}   {e.type:<16}{on_off(self.reaches(e)):<7}{on_off(e.hdmi):<6}1.10.02  {e.mode:<7}"
                f"{e.resolution:02d}    0       {e.name}",
                "    >>Fix    Vid /Aud /IR  /Ser /USB /CEC   MCast Video Mute",
                f"             {f['video']:03d} /{f['audio']:03d} /{f['ir']:03d} /{f['serial']:03d} "
                f"/{f['usb']:03d} /{f['cec']:03d}   On    {on_off(e.output):<6}{on_off(e.mute)}",
                "    >>Sel    Vid /Aud /IR  /Ser /USB /CEC ",
                f"             {r['video']:03d} /{r['audio']:03d} /{r['ir']:03d} /{r['serial']:03d} "
                f"/{r['usb']:03d} /{r['cec']:03d} ",
                "    >>SAC    OSP   SGEn/Br/Bit",
                f"      ARC    4     {e.guest_column()}",
            ]
        return rows + [
            "    >>Pin    IOVOL/IODIR/IODAT IRVOL RLY   PHY",
            "      (1)    12    Out   0     12    Open  Copper",
            "      (2)    12    Out   0           Open",
            "    >>IM     MAC",
            f"      Static {e.mac}",
            "    >>IP               GW               SM",
            f"      {pad_ip(e.ip)}  169.254.001.001  255.255.000.000",
        ]

    def detail_block(self, kind, ids):
        """The block for one endpoint, or for every one of them when asked for id 000."""
        rows = []
        for eid in ids:
            rows += ([""] if rows else []) + self.detail_rows(kind, eid)
        return self.block(
            f"X4UH-CB {'Encoder' if kind == 'ENC' else 'Decoder'} Info", rows
        )

    def search_block(self):
        sections = []
        for kind, noun in (("ENC", "Encoder"), ("DEC", "Decoder")):
            endpoints = self.table(kind)
            rows = [f"==New {noun}", "None", "", f"==System Control {noun}"]
            rows.append("Index   IP               MAC                ID")
            for index, eid in enumerate(sorted(endpoints), 1):
                e = endpoints[eid]
                rows.append(f"{index:03d}     {pad_ip(e.ip):<17}{e.mac}  {eid:03d}")
            sections.append("\r\n".join(rows))
        # Alone among the blocks it has no empty line in front of it and no
        # firmware line, and a bare LF where the empty line after its title goes.
        head = f"{RULE}\r\n              Search Device Result Info\r\n\n"
        return head + "\r\n\r\n".join(sections) + f"\r\n{RULE}\r\n\r\n"

    def handle(self, line, session=None):
        """Returns the reply text before the prompt, or None for no reply at all."""
        # Stripped and put in capitals as bytes: as text, some bytes above 0x7F
        # are whitespace, and the capitals of others no longer fit in a byte.
        typed_length = len(line)
        line = line.replace(b"\t", b" ").strip()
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
                if session:
                    session.closing = True
                return None
            return "[ERROR]Error answer, RESET process ignored."
        first = match(r"\S+", cmd).group()
        if first == "EXITGUEST" and not self.exit_succeeds:
            log("EXITGUEST at a prompt: closing the sender's connection")
            if session:
                session.closing = True
            return "\r\n"
        if cmd == "EXITGUEST":
            return "[SUCCESS]Exit guest."
        if first in ("?", "HELP"):
            return self.help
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
        # Trailing words are ignored after a complete TOV GET.
        get = match(r"^TOV GET (\S+)\s*(.*)$", cmd)
        thing, query = get.groups() if get else (None, "")
        if thing in ("ENC", "DEC"):
            endpoints = self.table(thing)
            m = match(r"(\d+) STATUS", query)
            if not m:
                return unknown(thing)
            eid = int(m.group(1))
            ids = sorted(endpoints) if eid == 0 else [eid] if eid in endpoints else []
            if not ids:
                return f"[ERROR]{'Encoder' if thing == 'ENC' else 'Decoder'} {eid:03d} does not exist."
            return self.detail_block(thing, ids)
        m = match(r"(\d+) (STATUS|LEVEL)( |$)", query)
        if thing == "GPIO" and m:
            port = int(m.group(1))
            if port and port not in self.gpio:
                return "[ERROR]Param range error."
            # GPIO 0 is all of them.
            ports = sorted(self.gpio) if port == 0 else [port]
            if m.group(2) == "STATUS":
                rows = [self.gpio_row(p) for p in ports]
                return self.block(
                    "X4UH-CB GPIO Info", ["GPIO   DIR    Set   Get", *rows]
                )
            if port == 0:
                levels = " ".join(str(self.gpio[p]["input"]) for p in ports)
                return f"[SUCCESS]Get all GPIO real input level: {levels}."
            return f"[SUCCESS]Get GPIO {port:02d} real input level {self.gpio[port]['input']}."
        if thing == "SEARCH" and query.startswith("STATUS"):
            return self.search_block()
        m = match(r"(\d+) STATUS", query)
        if thing == "WALL" and m:
            if int(m.group(1)) > 9:
                return "[ERROR]Video wall index range: 1~9."
            return self.block(
                "X4UH-CB Video Wall Info", self.wall_rows(int(m.group(1)))
            )
        # TOV GET alone, or with a word it does not know in place of the object.
        if (thing and thing not in GET_OBJECTS) or (
            not get and (cmd == "TOV GET" or cmd.startswith("TOV GET "))
        ):
            if self.reference_wording:
                return unknown("GET")
            return '[ERROR]Unknown parameter. Type "HELP" for more reference.'
        m = match(r"^TOV SET (ENC|DEC) (\d+) (.*)$", cmd)
        if m:
            typed = line.decode("latin-1")
            return self.set_endpoint(
                m.group(1), int(m.group(2)), m.group(3), typed, session, typed_length
            )
        # The PRESET and NETWORK commands are not implemented, so a valid one
        # gets its family's error as well.
        m = match(r"^TOV SET (ENC|DEC|NETWORK)( |$)", cmd)
        if m:
            return unknown(m.group(1))
        m = match(r"^TOV SET GPIO (\d+) (LEVEL|DIR) (\S+)$", cmd)
        if m:
            port, keyword, value = int(m.group(1)), m.group(2), m.group(3)
            if port > 4:
                return "[ERROR]Param range error."
            if keyword == "LEVEL" and value in GPIO_LEVELS:
                level = GPIO_LEVELS[value]
                # Setting a level makes an input an output. What GPIO 0 does
                # with a level has not been seen, so it sets none.
                if port:
                    self.gpio[port].update(level=level, direction="Out")
                return f"[SUCCESS]Set GPIO {port:02d} output level {level}."
            if keyword == "DIR" and value in ("IN", "OUT"):
                word = "input" if value == "IN" else "output"
                for p in sorted(self.gpio) if port == 0 else [port]:
                    self.gpio[p]["direction"] = value.capitalize()
                if port == 0:
                    return f"[SUCCESS]Set all GPIO as {word} port."
                return f"[SUCCESS]Set GPIO {port:02d} as {word} port."
        if cmd.startswith("TOV SET GPIO "):
            return unknown("SET GPIO")
        m = match(r"^TOV APPLY WALL (\d+) PRESET (\d+)$", cmd)
        if m:
            wall, preset = int(m.group(1)), int(m.group(2))
            if not 1 <= wall <= 9:
                return "[ERROR]Video wall index range: 1~9."
            members = [d for d in self.decoders.values() if d.wall == wall]
            if not members:
                return f"[ERROR]Video wall {wall} does not exist."
            if preset != 1:
                return f"[ERROR]Video wall {wall} config {preset} does not exist."
            for decoder in members:
                decoder.join_wall()
            return "[SUCCESS]Apply preset: Preset 1."
        # TOV SET alone, or with a word it does not know.
        if cmd == "TOV SET" or cmd.startswith("TOV SET "):
            return '[ERROR]Unknown parameter. Type "HELP" for more reference.'
        return "[ERROR]Command not found."

    def set_endpoint(self, kind, eid, args, raw, session=None, length=0):
        endpoints = self.table(kind)
        noun = "encoder" if kind == "ENC" else "decoder"
        if eid != 0:
            if eid not in endpoints:
                return f"[ERROR]{noun.capitalize()} {eid:03d} does not exist."
            return self.set_one(kind, eid, args, raw, session, length)
        if args == "GUEST":
            return f"[ERROR]Command does not support setting all {noun}s."
        # A line for each endpoint that refuses, then one for those that did not.
        errors, done = [], []
        for t in sorted(endpoints):
            reply = self.set_one(kind, t, args, raw, session, length)
            m = match(r"^SWITCH (\d+) (\w+)( |$)", args)
            if m and reply.endswith(" is offline."):
                # It prints the refusal and keeps the route all the same.
                endpoints[t].switch(int(m.group(1)), m.group(2))
            if reply.startswith("[SUCCESS]"):
                done = [reply.replace(f"{noun} {t:03d}", f"all {noun}s")]
            elif reply not in errors:
                errors.append(reply)
        if not done and "not assign to video wall" in errors[0]:
            return "[ERROR]No decoder assigned to video wall."
        return "\r\n".join(errors + done)

    def set_one(self, kind, eid, args, raw, session, length):
        """Runs TOV SET ENC|DEC on one endpoint, which is there."""
        endpoint = self.table(kind)[eid]
        noun = "encoder" if kind == "ENC" else "decoder"
        # An offline endpoint takes nothing but OUTPUT ON and OFF.
        if not self.reaches(endpoint) and not match(r"^OUTPUT (ON|OFF)( |$)", args):
            return f"[ERROR]{noun.capitalize()} {eid:03d} is offline."
        m = match(r"^SWITCH (\d+) (\w+)( |$)", args)
        if kind == "DEC" and m:
            encoder, signal = int(m.group(1)), m.group(2)
            if signal != "ALL" and signal not in SIGNALS:
                return unknown("DEC")
            if encoder and encoder not in self.encoders:
                return f"[ERROR]Encoder {encoder:03d} does not exist."
            if endpoint.mode == "VW":
                return f"[ERROR]Decoder {eid:03d} can not change source in vw mode."
            # A real X4UH-CB refuses a source for RS232 alone, and takes 000 for
            # it. ALL switches such a decoder, its RS-232 too.
            if signal == "RS232" and encoder and endpoint.guest_on:
                return (
                    f"[ERROR]Decoder {eid:03d} can not change source in guest mode."
                )
            endpoint.switch(encoder, signal)
            if self.reference_wording:
                word = "" if signal == "ALL" else REFERENCE_WORDS[signal] + " "
                return (
                    f"[SUCCESS]Set decoder {eid:03d} {word}from encoder {encoder:03d}."
                )
            if signal == "ALL" and not encoder:
                return f"[SUCCESS]Set decoder {eid:03d} VARSUC unselect encoder."
            if signal == "ALL":
                return f"[SUCCESS]Set decoder {eid:03d} from encoder {encoder:03d}."
            if not encoder:
                return f"[SUCCESS]Set decoder {eid:03d} unlocking {SIGNAL_WORDS[signal]} signals."
            return f"[SUCCESS]Set decoder {eid:03d} {SIGNAL_WORDS[signal]} from encoder {encoder:03d}."
        m = match(r"^OUTPUT (ON|OFF)( |$)", args)
        if kind == "DEC" and m:
            endpoint.output = m.group(1) == "ON"
            return f"[SUCCESS]Set decoder {eid:03d} output {m.group(1).lower()}."
        m = match(r"^OUTPUT MUTE (ON|OFF)( |$)", args)
        if kind == "DEC" and m:
            endpoint.mute = m.group(1) == "ON"
            return f"[SUCCESS]Set decoder {eid:03d} output mute {m.group(1).lower()}."
        m = match(r"^OUTPUT OSD (ON|OFF)( |$)", args)
        if kind == "DEC" and m:
            verb = "Show" if m.group(1) == "ON" else "Hide"
            return f"[SUCCESS]{verb} OSD on decoder {eid:03d}."
        m = match(r"^MODE (MX|VW)( |$)", args)
        if kind == "DEC" and m:
            if m.group(1) == "VW" and endpoint.wall is None:
                return f"[ERROR]Decoder {eid:03d} not assign to video wall."
            endpoint.mode = m.group(1)
            if endpoint.mode == "VW":
                endpoint.fixed = dict.fromkeys(endpoint.fixed, 0)
                endpoint.join_wall()
            return f"[SUCCESS]Set decoder {eid:03d} to {'video wall' if m.group(1) == 'VW' else 'matrix'} mode."
        m = match(r"^OUTPUT RESOLUTION (\d+)( |$)", args)
        if kind == "DEC" and m:
            code = int(m.group(1))
            if code >= len(RESOLUTIONS):
                return '[ERROR]DEC param out of range. Type "HELP" for more reference.'
            # The status blocks show the new resolution a second after the reply.
            later(1, setattr, endpoint, "resolution", code)
            return f"[SUCCESS]Set decoder {eid:03d} resolution to {RESOLUTIONS[code]}."
        m = match(r"^AUDIO INPUT (HDMI|ANA)( |$)", args)
        if kind == "ENC" and m:
            endpoint.audio = m.group(1)
            return f"[SUCCESS]Set encoder {eid:03d} audio select {AUDIO_WORDS[m.group(1)]}."
        m = match(r"^EDID COPY (\d+)$", args)
        if kind == "ENC" and m:
            source = int(m.group(1))
            decoder = self.decoders.get(source)
            # The EDID comes from the display on the decoder.
            if decoder and not self.reaches(decoder):
                return f"[ERROR]Decoder {source:03d} is offline."
            if not (decoder and decoder.hdmi):
                return f"[ERROR]Decoder {source:03d} not connect."
            endpoint.edid = f"CP{source:03d}"
            endpoint.edid_copied_at = time.monotonic()
            return f"[SUCCESS]Copy decoder {source:03d} edid to encoder {eid:03d}."
        m = match(r"^EDID DEFAULT (\d+)$", args)
        # The other defaults were never set, so what names them is not known.
        if kind == "ENC" and m and int(m.group(1)) == 0:
            endpoint.edid = "DF000"
            return (
                f"[SUCCESS]Set encoder {eid:03d} edid with default edid:"
                " 1080P,Stereo Audio 2.0 SDR."
            )
        m = match(r"^IR SEND( (.*))?$", args)
        if m:
            if length > IR_LINE_LIMIT:
                self.hold = 0.5
                return "[ERROR]IR data format is illegal."
            words = (m.group(2) or "").split()
            log(
                f"IR -> {kind} {eid:03d}: {len(words)} words: {' '.join(words[:6])} ..."
            )
            # A controller answers a code of more than 16 burst pairs (32 words
            # behind the 4-word header) 3 s late, and runs nothing else meanwhile.
            if len(words) > 36:
                self.hold = self.long_ir_delay
            return f"[SUCCESS]Send IR data to {noun} {eid:03d} done."
        m = match(r"^SENDGUEST (HEX|ASCII) ?(.*)$", args)
        if m and self.sendguest:
            if not endpoint.guest_on:
                return enable_first(kind, eid, "ON GUEST")
            if len(m.group(2)) > SENDGUEST_LIMIT:
                return "[ERROR]The data length exceeds 200 bytes."
            if m.group(1) == "ASCII":
                # The message as it was typed, not in capitals.
                data = raw[len(raw) - len(m.group(2)) :].encode("latin-1")
            else:
                # What is not hex is left out, and a lone digit is a byte.
                digits = re.sub(r"\s", "", m.group(2))
                data = bytes(
                    int(byte, 16) for byte in re.findall(r"[0-9A-F]{1,2}", digits)
                )
            if data:
                log(f"SERIAL -> {kind} {eid:03d}: {data!r}")
                self.to_device(kind, eid, data)
            return f"[SUCCESS]Set {noun} {eid:03d} serial guest message success."
        m = match(r"^CEC SEND (.+)$", args)
        if m:
            log(f"CEC -> {kind} {eid:03d}: {m.group(1)}")
            return f"[SUCCESS]Send CEC data to {noun} {eid:03d} done."
        m = match(r"^GUEST (ON|OFF) BR (\d+) BIT (\w+)$", args)
        if m:
            baud, bits = int(m.group(2)), m.group(3).lower()
            if baud >= len(BAUD_RATES):
                return "[ERROR]Baudrate value error."
            if bits[0] not in "5678":
                return "[ERROR]Data bits: 5~8."
            endpoint.guest_on = m.group(1) == "ON"
            endpoint.guest_baud = baud
            endpoint.guest_bits = bits
            endpoint.listener_back_at = time.monotonic() + self.listener_down
            log(
                f"GUEST CONFIG {kind} {eid:03d}: {m.group(1)} {BAUD_RATES[baud]} {bits}"
            )
            return "[SUCCESS]Set serial guest mode config done."
        if args == "GUEST":
            words = "GUEST ON" if kind == "ENC" else "ON GUEST"
            if not endpoint.guest_on:
                return enable_first(kind, eid, words)
            if (
                endpoint.guest_port_down
                or time.monotonic() < endpoint.listener_back_at
            ):
                # Seen for a decoder; an encoder's is the same sentence about an encoder.
                return f"[ERROR]Connect to {noun} {eid:03d} guest port 6752 failed."
            owner = session if self.guest_per_session and session else self
            owner.guest = (kind, eid)
            log(f"GUEST MODE entered for {kind} {eid:03d}")
            return None
        if args == "REBOOT":
            self.reboot(endpoint)
            return f"[SUCCESS]Set {noun} {eid:03d} reboot and apply all the new config."
        m = match(r"^LED ON (\d+)( |$)", args)
        if m:
            return f"[SUCCESS]Flash power LED on {noun} {eid:03d} and keep {int(m.group(1))} seconds."
        m = match(r"^RELAY (\d+) (OPEN|CLOSE)$", args)
        if m and int(m.group(1)) not in (1, 2):
            return "[ERROR]IO number error."
        if m:
            return f"[SUCCESS]Set {noun} {eid:03d} Relay {m.group(1)} {m.group(2).lower()}."
        m = match(r"^IO (\d+) OUT ([01])$", args)
        if m and int(m.group(1)) not in (1, 2):
            return "[ERROR]IO number error."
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
        # What this client has typed since its last CR.
        self.line = b""
        # The end of what it last sent in guest mode, for an EXITGUEST split
        # across writes.
        self.exit_tail = b""
        self.closing = False
        self.outbox = collections.deque()
        self.paused = False

    def connection_made(self, transport):
        self.transport = transport
        if not self.controller.network:
            transport.abort()
            return
        self.controller.sessions.add(self)
        log(f"connect {transport.get_extra_info('peername')}")
        if self.controller.busy:
            self.controller.backlog.append((self, None))
        else:
            self.greet()

    def greet(self):
        if self.controller.banner == "none":
            return
        if self.controller.banner == "welcome":
            self.send(TELNET_OPTIONS + greeting(self.controller.firmware))
        self.send(PROMPT)
        self.flush()

    def connection_lost(self, exc):
        self.controller.sessions.discard(self)
        self.outbox.clear()
        if self.guest:
            kind, eid = self.guest
            log(f"GUEST MODE left for {kind} {eid:03d}: its client disconnected")
        log("disconnect")

    def data_received(self, data):
        self.controller.receive(self, self.unframe(data))

    def send(self, data):
        if self.outbox and isinstance(self.outbox[-1], bytes):
            self.outbox[-1] += data
        else:
            self.outbox.append(data)

    def pause(self):
        """Ends a write here, so that what follows arrives a moment later."""
        if self.outbox and isinstance(self.outbox[-1], bytes):
            self.outbox.append(GAP)

    def hang_up(self):
        """Closes the connection once everything queued for it has been written."""
        self.outbox.append(None)

    def flush(self):
        if self.transport.is_closing():
            self.outbox.clear()
        while self.outbox and not self.paused:
            item = self.outbox.popleft()
            if item is None:
                self.outbox.clear()
                self.transport.close()
            elif item is GAP:
                self.paused = True
                asyncio.get_running_loop().call_later(FRAGMENT_GAP, self.resume)
            else:
                self.transport.write(item)

    def resume(self):
        self.paused = False
        self.flush()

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
            elif verb == "network":
                controller.set_network({"on": True, "off": False}[words[1].lower()])
            elif verb == "signal":
                controller.encoders[int(words[2])].signal = words[3].lower() == "on"
            elif verb == "hdmi":
                controller.decoders[int(words[2])].hdmi = words[3].lower() == "on"
            elif verb == "route":
                signal = words[5].upper() if len(words) > 5 else "ALL"
                controller.decoders[int(words[2])].switch(int(words[4]), signal)
            elif verb == "wall":
                wall = words[3].lower()
                controller.decoders[int(words[2])].wall = (
                    None if wall == "off" else int(wall)
                )
            elif verb == "guestport":
                endpoint = controller.table(words[1].upper())[int(words[2])]
                endpoint.guest_port_down = words[3].lower() != "on"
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
            elif verb == "device":
                endpoint = controller.table(words[1].upper())[int(words[2])]
                mode = words[3].lower()
                if mode == "reply":
                    endpoint.device = (
                        line.split(None, 4)[4]
                        .encode()
                        .decode("unicode_escape")
                        .encode("latin-1")
                    )
                else:
                    endpoint.device = {"echo": "echo", "off": None}[mode]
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


def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--port", type=int, default=2323)
    parser.add_argument("--encoders", type=int, default=4)
    parser.add_argument("--decoders", type=int, default=4)
    parser.add_argument(
        "--exit-succeeds",
        action="store_true",
        help="answer EXITGUEST at a normal prompt with [SUCCESS]Exit guest. and keep"
        " the connection, where a real controller closes it",
    )
    parser.add_argument(
        "--prompt-after-exit",
        action="store_true",
        help="print an empty line and a prompt after the verdict on EXITGUEST in"
        " guest mode, where a real controller prints the verdict alone",
    )
    parser.add_argument(
        "--no-echo",
        action="store_true",
        help="do not echo what is typed at the prompt",
    )
    parser.add_argument(
        "--echo-fragments",
        action="store_true",
        help="send the echo a few characters at a time, in writes of their own",
    )
    parser.add_argument(
        "--reference-wording",
        action="store_true",
        help="word two replies as the API reference does: [ERROR]GET unknow param."
        " for a word TOV GET does not know, and usb in small letters",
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
        help="what a client is sent on connect: the Telnet options, the greeting and"
        " the prompt, the prompt alone, or nothing",
    )
    parser.add_argument(
        "--device-echo",
        action="store_true",
        help="put a device on every port that answers what leaves the port with the"
        " same bytes, as TX wired to RX would",
    )
    parser.add_argument(
        "--long-ir-delay",
        type=float,
        default=LONG_IR_DELAY,
        metavar="SECONDS",
        help="answer an IR code of more than 16 burst pairs this late and take in"
        " nothing meanwhile, from any client (3 unless it says otherwise)",
    )
    parser.add_argument(
        "--network-return",
        type=float,
        default=10,
        metavar="SECONDS",
        help="how long `network on` lists every endpoint offline, as firmware 1.10.01"
        " did for 5 to 15 s",
    )
    parser.add_argument(
        "--firmware",
        choices=FIRMWARES,
        default=FIRMWARES[0],
        help="the controller firmware to print and to answer as: 1.10.01 rejects"
        " SENDGUEST",
    )
    return parser.parse_args(argv)


def build(args):
    return Controller(
        args.encoders,
        args.decoders,
        exit_succeeds=args.exit_succeeds,
        prompt_after_exit=args.prompt_after_exit,
        echo=not args.no_echo,
        echo_fragments=args.echo_fragments,
        reference_wording=args.reference_wording,
        cr_prompt=not args.no_cr_prompt,
        blank_line=not args.no_blank_line,
        sendguest=not args.no_sendguest,
        guest_per_session=args.guest_per_session,
        banner=args.banner,
        device_echo=args.device_echo,
        long_ir_delay=args.long_ir_delay,
        network_return=args.network_return,
        firmware=args.firmware,
    )


async def main():
    args = parse_args()
    controller = build(args)
    server = await asyncio.get_running_loop().create_server(
        lambda: Session(controller), "0.0.0.0", args.port
    )
    log(
        f"ToVi emulator on port {args.port}: {args.encoders} encoders, {args.decoders} decoders, firmware {args.firmware}"
    )
    async with server:
        await asyncio.gather(server.serve_forever(), console(controller))


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
