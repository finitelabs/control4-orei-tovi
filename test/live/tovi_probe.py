#!/usr/bin/env python3
"""Step-by-step probe of an X4UH-CB command line that logs every byte with timing.

Steps run in order, on connection A unless prefixed b: to g:, which runs the step
on another connection (opened on first use). Any step may carry a time limit in
seconds, for example cmd@3:<text>.

  banner            read whatever the controller prints by itself for 2 s
  cr                send a bare CR
  cmd:<text>        send <text> + CR and collect the answer
  raw:<hex bytes>   send exactly these bytes (e.g. raw:6b 61 20 30 31 20 66 66 0d)
  text:<text>       send exactly this text, no terminator
  wait:<seconds>    just listen
  settle:<seconds>  listen until output has arrived and then stopped for a second
  sync:<phase>      listen until the wall clock's seconds modulo 10 reach <phase>
  reopen            close this connection if open and open a new one
  close             close the connection

Example: python3 -I test/live/tovi_probe.py <controller-ip> --log probe.log \\
    banner cr "cmd:TOV GET STATUS" "b:banner" "b:cr"
"""

import argparse
import select
import socket
import sys
import time

IAC, DONT, DO, WONT, WILL, SB, SE = 255, 254, 253, 252, 251, 250, 240


def stamp():
    now = time.time()
    return (
        time.strftime("%H:%M:%S", time.localtime(now))
        + f".{int(now * 1000) % 1000:03d}"
    )


class Conn:
    def __init__(self, name, host, port, out):
        self.name, self.out = name, out
        self.closed = False
        self.sent = time.monotonic()
        self.sock = socket.create_connection((host, port), timeout=10)
        self.sock.setblocking(False)
        self.note(f"connected to {host}:{port}")

    def note(self, message):
        line = f"{stamp()} {self.name} {message}"
        print(line, flush=True)
        if self.out:
            self.out.write(line + "\n")
            self.out.flush()

    def send(self, data):
        if self.closed:
            self.note(f"-- not sent, connection is closed: {data!r}")
            return
        self.note(f"-> {data!r}")
        self.sent = time.monotonic()
        self.sock.sendall(data)

    def negotiate(self, chunk):
        """Refuse every Telnet option, as the driver does, and return the plain data."""
        plain, reply, i = bytearray(), bytearray(), 0
        while i < len(chunk):
            byte = chunk[i]
            if byte != IAC:
                plain.append(byte)
                i += 1
            elif i + 1 >= len(chunk):
                break
            elif chunk[i + 1] == IAC:
                plain.append(IAC)
                i += 2
            elif chunk[i + 1] in (WILL, DO, WONT, DONT):
                if i + 2 < len(chunk) and chunk[i + 1] in (WILL, DO):
                    reply += bytes(
                        [IAC, DONT if chunk[i + 1] == WILL else WONT, chunk[i + 2]]
                    )
                i += 3
            elif chunk[i + 1] == SB:
                end = chunk.find(bytes([IAC, SE]), i + 2)
                i = len(chunk) if end < 0 else end + 2
            else:
                i += 2
        if reply:
            self.note(f"-> {bytes(reply)!r}  (refusing Telnet options)")
            self.sock.sendall(bytes(reply))
        return bytes(plain)

    def read(self, seconds, quiet=None):
        """Listen for `seconds`, or until `quiet` seconds pass after the last byte."""
        got, last = b"", None
        end = time.monotonic() + seconds
        while not self.closed:
            now = time.monotonic()
            if now >= end or (quiet and last and now - last >= quiet):
                break
            ready, _, _ = select.select([self.sock], [], [], 0.05)
            if not ready:
                continue
            try:
                chunk = self.sock.recv(4096)
            except BlockingIOError:
                continue
            except OSError as err:
                self.note(f"<- socket error: {err}")
                self.closed = True
                break
            if chunk == b"":
                self.note(
                    f"<- CLOSED by the controller  (+{(time.monotonic() - self.sent) * 1000:.0f} ms)"
                )
                self.closed = True
                break
            last = time.monotonic()
            self.note(f"<- {chunk!r}  (+{(last - self.sent) * 1000:.0f} ms)")
            got += self.negotiate(chunk)
        if not got and not self.closed:
            self.note(f"<- nothing in {seconds:g} s")
        return got

    def close(self):
        if not self.closed:
            self.note("closing")
            self.sock.close()
            self.closed = True


def run(step, conn):
    kind, _, arg = step.partition(":")
    kind, _, limit = kind.partition("@")
    limit = float(limit) if limit else None
    if kind == "banner":
        conn.read(limit or 2)
    elif kind == "cr":
        conn.send(b"\r")
        conn.read(limit or 3, quiet=0.7)
    elif kind == "cmd":
        conn.send(arg.encode("latin-1") + b"\r")
        conn.read(limit or 8, quiet=1.0)
    elif kind == "raw":
        conn.send(bytes.fromhex(arg))
        conn.read(limit or 4, quiet=1.0)
    elif kind == "text":
        conn.send(arg.encode("latin-1"))
        conn.read(limit or 4, quiet=1.0)
    elif kind == "wait":
        conn.read(float(arg))
    elif kind == "settle":
        conn.read(float(arg), quiet=1.0)
    elif kind == "sync":
        conn.read((float(arg) - time.time() % 10) % 10)
    elif kind == "close":
        conn.close()
    else:
        sys.exit(f"unknown step: {step}")


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("host")
    parser.add_argument("--port", type=int, default=23)
    parser.add_argument("--log", help="append the transcript to this file")
    parser.add_argument("steps", nargs="+")
    args = parser.parse_args()
    out = open(args.log, "a") if args.log else None
    if out:
        out.write(
            f"\n=== {time.strftime('%Y-%m-%d %H:%M:%S')} {args.host}:{args.port} {args.steps}\n"
        )
    conns = {}
    try:
        for step in args.steps:
            name = "A"
            if len(step) > 2 and step[1] == ":" and step[0] in "bcdefg":
                name, step = step[0].upper(), step[2:]
            if step == "reopen":
                if name in conns:
                    conns[name].close()
                conns[name] = Conn(name, args.host, args.port, out)
                continue
            if name not in conns:
                conns[name] = Conn(name, args.host, args.port, out)
            run(step, conns[name])
    finally:
        for conn in conns.values():
            conn.close()


if __name__ == "__main__":
    main()
