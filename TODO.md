# TODO before the first release

Known loose ends from field testing. Delete this file before tagging a release.

## Verify on the field-test system

- [ ] **Echo of a long command.** The longest command seen echoed on hardware
  was 56 characters, and it came back whole. If the controller cuts a long echo
  to fewer than 48 characters, every long command (IR codes) times out on an
  echoing connection. Send a long IR code and read the Ultra log; record the
  result in the "Echo of a long command" row of `docs/hardware-validation.md`.
- [ ] **The `From` column of `TOV GET STATUS`.** One decoder reported `From 000`
  while its own detail block showed video selected from encoder 3. The driver
  takes a decoder's video source from `From` (`src/tovi/system.lua`), so it may
  show a decoder with no source when it has one. Find out what `From` means and
  read the source from the right place.
- [ ] **CR right after the exit verdict.** Fast guest-mode recovery sends its CR
  the moment `[SUCCESS]Exit guest.` arrives; the captures only show a CR a
  second or more after it. Capture it once.
- [ ] **128x128 first discovery** on a controller. 64x64 took about 2 s.
- [ ] **Two-way serial.** With TX wired to RX on a decoder, guest mode returned
  nothing (controller 1.10.03, endpoints 1.10.01). Retest after an endpoint
  firmware update, and test the endpoint's own serial port (TCP 6752) directly.
  Until then pass-through is send-only, and device drivers that wait for replies
  (a TV driver in serial mode, for example) run slowly. Once received bytes come
  back, two designs are open: a guest exchange on the driver's one connection
  (enter, write, collect the reply, leave with a bare `EXITGUEST`, using the
  timings in section 5 of `docs/hardware-validation.md`), or a connection to the
  endpoint's own port 6752 where Control4 can reach the endpoint network.

## Decide

- [ ] **RS-232 routing on a decoder with a bound serial driver.** The driver
  configures the port with `GUEST ON` and never sends `GUEST OFF`, and the
  controller refuses RS-232 routes to that decoder
  (`can not change source in guest mode`). With RS-232 Follows Video set to Yes,
  every switch logs a warning. Skip the RS-232 follow for those decoders, send
  `GUEST OFF` when the serial driver is unbound, or both.
- [ ] **Room Off Action default.** Turn Off Decoder Output blanks the display
  when a room switches to a source outside the matrix. Consider Leave Connected
  as the default.
- [ ] **Firmware that rejects `SENDGUEST`.** Say so once, instead of one warning
  per serial send.
- [ ] **Slow commands.** Log when a command waited in the queue, or took, more
  than about 2 s.

## Known limitations: accept or fix

- [ ] Guest mode started by another client while the driver is connected takes
  about 100 s to clear. Found at connect, it clears in about 6 s.
- [ ] The first command on each connection is paired by the old rule until an
  echo has been seen, so another client's output can be taken for that one
  reply.
- [ ] IR and RS-232 bindings stop at 495 endpoints (binding ids 10-999), which
  is beyond the largest size.
- [ ] A raw command typed with spaces around it loses its echo line in the
  reply.
- [ ] Endpoints that vanish from the status table are announced in key order
  (Decoder 10 before Decoder 2).

## Release chores

- [ ] CHANGELOG: version heading for the first release.
- [ ] Product URL in the documentation.
- [ ] DriverCentral: Revisions tab, Current Driver Version, size files, and the
  listing page that returns "Page Not Found".
- [ ] Field tester: remove and re-add the driver for the new programming
  surface, with the PoE example from the documentation.
- [ ] Keep the untracked files under `docs/` (vendor files, hardware captures,
  probe) out of the repository: add an ignore rule or move them.
- [ ] Before making the repository public, check that fixtures and docs carry no
  details of the field-test site.
- [ ] Delete this file, then tag the release.
