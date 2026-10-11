# Live controller testing

Tools for exercising the driver on a real Control4 controller without OREI
hardware. Nothing here ships or runs in CI.

- `../emulator/tovi_emulator.py` serves the ToVi command line over Telnet. Run it
  on a machine the controller can reach (`make emulator`, port 2323), and point
  the driver's **IP Address** and **Port** at it.
- `tovi_test_device/` is a minimal device driver that consumes IR (`IR_OUT`) and
  serial (`RS_232`) through the standard Director calls any device driver uses.
  Package it with
  `cd test/live/tovi_test_device && zip ../tovi_test_device.c4z driver.xml driver.lua`,
  add it to the project, and bind its **IR** and **Serial** connections to an
  encoder's or decoder's IR and RS-232 connections on the ToVi driver. Its actions
  send IR (pulse, a one-second hold, a toggle code three times) and serial. The
  emulator log shows what reached the controller, and **Last Serial Received**
  shows replies (type `serial dec 1 OK\r` into the emulator with the driver in
  Two-Way serial mode).
