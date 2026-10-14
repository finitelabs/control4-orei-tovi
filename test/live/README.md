# Live controller testing

Tools for exercising the driver on a real Control4 controller without OREI
hardware. Nothing here ships or runs in CI.

- `../emulator/tovi_emulator.py` serves the ToVi command line over Telnet. Run it
  on a machine the controller can reach (`make emulator`, port 2323), and point
  the driver's **IP Address** and **Port** at it. To change what it does, run it
  directly, `python3 test/emulator/tovi_emulator.py --port 2323`, with any of:
  - `--exit-closes`: hang up on a client that sends `EXITGUEST` at a normal
    prompt.
  - `--no-cr-prompt`: print no prompt for an empty line.
  - `--no-blank-line`: print the prompt straight after a one-line reply, with no
    empty line between them.
  - `--no-sendguest`: reject `SENDGUEST`, as firmware older than 1.10.03 does.
  - `--guest-per-session`: put only the client that sends `... GUEST` into guest
    mode, and end it when that client disconnects as well as on `EXITGUEST`.
    Without it guest mode belongs to the one command line every client shares.
  - `--banner welcome|prompt|none`: what a client is sent on connect: a welcome
    line and the prompt (the default), the prompt alone, or nothing.
- `tovi_test_device/` is a minimal device driver that consumes IR (`IR_OUT`) and
  serial (`RS_232`) through the standard Director calls any device driver uses.
  Package it with
  `cd test/live/tovi_test_device && zip ../tovi_test_device.c4z driver.xml driver.lua`,
  add it to the project, and bind its **IR** and **Serial** connections to an
  encoder's or decoder's IR and RS-232 connections on the ToVi driver. Its actions
  send IR (pulse, a one-second hold, a toggle code three times) and serial. The
  emulator log shows what reached the controller.
