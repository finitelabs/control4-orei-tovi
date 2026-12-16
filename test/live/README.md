# Live controller testing

Tools for exercising the driver on a real Control4 controller without OREI
hardware. Nothing here ships or runs in CI.

- `../emulator/tovi_emulator.py` serves the ToVi command line over Telnet. Run it
  on a machine the controller can reach (`make emulator`, port 2323), and point
  the driver's **IP Address** and **Port** at it. With no flags it does what an
  X4UH-CB on firmware 1.10.03 does: it sends the Telnet options and the greeting
  on connect, echoes what is typed, hangs up on a client that sends `EXITGUEST`
  at a normal prompt, and keeps guest mode for the one command line every client
  shares. It reads the `HELP` text from `../fixtures/hardware/help.txt` and
  prints three lines of it when that file is missing. To change what it does,
  run it directly, `python3 test/emulator/tovi_emulator.py --port 2323`, with
  any of:
  - `--firmware 1.10.03|1.10.01`: the controller firmware to print and to answer
    as. 1.10.03 is the default.
  - `--encoders N`, `--decoders N`: how many of each there are, four by default.
  - `--long-ir-delay SECONDS`: how long an IR code of more than 16 on/off pairs
    takes: three seconds on 1.10.01 and no time on 1.10.03 by default.
  - `--network-return SECONDS`: how long every endpoint is listed offline after
    `network on` is typed, ten seconds by default.
  - `--exit-succeeds`: answer `EXITGUEST` at a normal prompt with
    `[SUCCESS]Exit guest.` and keep the connection, as the API reference says.
  - `--prompt-after-exit`: print an empty line and a prompt after the verdict on
    `EXITGUEST` in guest mode. Without it the verdict is all there is, and the
    prompt comes with the next CR.
  - `--no-echo`: echo nothing, and print no empty line in front of a block.
  - `--echo-fragments`: send the echo a few characters at a time, each in a
    write of its own and the last of it with the reply.
  - `--reference-wording`: word two replies as the API reference does:
    `[ERROR]GET unknow param.` for a word `TOV GET` does not know, and `usb` in
    small letters.
  - `--no-cr-prompt`: print no prompt for an empty line.
  - `--no-blank-line`: print the prompt straight after a one-line reply, with no
    empty line between them.
  - `--no-sendguest`: reject `SENDGUEST`, as firmware older than 1.10.03 does.
  - `--guest-per-session`: put only the client that sends `... GUEST` into guest
    mode, and end it when that client disconnects as well as on `EXITGUEST`.
  - `--banner welcome|prompt|none`: what a client is sent on connect: the Telnet
    options, the greeting and the prompt (the default), the prompt alone, or
    nothing.
  - `--device-echo`: put a device on every endpoint's port that answers what
    leaves the port with the same bytes 20 ms later, as a port with TX wired to
    RX would. What it sends reaches a client only in guest mode for that port.

  An endpoint's port has to be set `GUEST ON` before `... GUEST` enters guest
  mode for it, for example `TOV SET DEC 001 GUEST ON BR 5 BIT 8n1`.

  What happens to the endpoints is typed into the emulator's terminal while it
  runs. `guestport dec 2 off` makes `TOV SET DEC 002 GUEST` answer
  `[ERROR]Connect to decoder 002 guest port 6752 failed.` although the port is
  set `GUEST ON`, and `guestport dec 2 on` lets it in again. `device dec 2 echo`
  puts a device that answers with what it receives on that decoder's port,
  `device dec 2 reply OK\r` one that answers anything with `OK` and a CR, and
  `device dec 2 off` takes it away. `serial dec 2 ...` sends bytes from that
  port at once. `help` lists the other commands.
- `tovi_probe.py` talks Telnet to a real X4UH-CB (or the emulator) one step at a
  time and logs every byte sent and received with its timing, on one or more
  connections at once. It is how the behaviour recorded in
  `docs/hardware-validation.md` was captured. `python3 -I test/live/tovi_probe.py --help`
  lists the steps. Disconnect the driver first (clear its **IP Address**): it
  shares the controller's one command line.
- `tovi_test_device/` is a minimal device driver that consumes IR (`IR_OUT`) and
  serial (`RS_232`) through the standard Director calls any device driver uses.
  Package it with
  `cd test/live/tovi_test_device && zip ../tovi_test_device.c4z driver.xml driver.lua`,
  add it to the project, and bind its **IR** and **Serial** connections to an
  encoder's or decoder's IR and RS-232 connections on the ToVi driver. Its actions
  send IR (pulse, a one-second hold, a toggle code three times) and serial (one
  query, or three in a row). The emulator log shows what reached the controller,
  and the device's **Last Received** and **Bytes Received** properties, and its
  Lua output, show what the ToVi driver handed back from the port.
