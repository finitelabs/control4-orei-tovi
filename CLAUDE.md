# Working on this driver

A Control4 driver for the OREI ToVi AV-over-IP matrix: one X4UH-CB controller,
reached over Telnet or its rear RS-232 port, with up to hundreds of encoders and
decoders. It ships in fixed sizes from 4x4 to 128x128.

Start here:

- `TODO.md`: the open items from field testing. It is deleted before the first
  release.
- `docs/hardware-validation.md`: what a real X4UH-CB does, where it differs from
  the vendor's API reference, and what is still unchecked on hardware.
- `CONTRIBUTING.md`: the template layout, the files the template manages, the
  build and the tests.
- `test/live/README.md`: the controller emulator, the Telnet probe, and the test
  device driver for a live Control4 controller.

## Rules

- **Hardware outranks the API reference.** Send the controller only what a real
  X4UH-CB has been seen to accept, and record every new hardware fact in
  `docs/hardware-validation.md`. A build that trusted the reference and wrote
  `EXITGUEST` on connect never connected: at a normal prompt the controller
  closes the connection of a client that sends it.
- **One command line.** Every Telnet, SSH and RS-232 client shares the
  controller's output and its guest mode, which outlives the connection that
  entered it. Anything that enters guest mode or writes `EXITGUEST` is designed
  against section 5 of `docs/hardware-validation.md`.
- **The session's connect logic is fragile.** Changes to the sync in
  `src/tovi/session.lua` keep `test/test_session_replay.lua` (real captured
  exchanges) and `test/test_session_fuzz.lua` passing, and get mutation testing
  before a build goes to a tester.
- **A fixed programming surface.** Variables, events and conditionals do not
  multiply with the number of endpoints: 2 variables, 8 events, 6 conditionals
  at every size. Per-endpoint IR and RS-232 bindings are wiring and stay, and
  the commands' endpoint pick-lists are built when Composer opens them.
- **Template files.** Files the template manages (listed in `CONTRIBUTING.md`;
  `.copier-answers.yml` pins the release) match the pinned template release
  before a PR merges. Fixes to the shared libraries go to
  `control4-driver-template`.
- **Repository content** never describes other drivers' implementations, and
  never names the field-test site, its people or its network. Test fixtures made
  from hardware captures are sanitized.
- **Pull requests.** Conventional commit subjects, no attribution lines. The
  `svc-finitelabs` bot reviews every push: read and address its findings before
  pushing again. Never merge or enable auto-merge without Derek's OK.
- **Live testing** uses only the `development` controller in the c4 MCP
  configuration, never `production`.

## Field testing

- One integrator tests the driver on a real system. Ask before sending a build;
  a build that changes the programming surface means removing and re-adding the
  driver there.
- The tester can grant VPN access to the controller. The controller answers
  nothing from outside its own subnets, so a VPN client needs a masquerade
  (source NAT) rule on the tester's router. Clear the driver's **IP Address** on
  that system while probing, since the driver shares the command line.
- Not in the repository, and never to be committed: the vendor's API reference
  (X4UH-CB API Commands Reference, firmware 1.10.03), OREI's own Control4 and
  RTI drivers, and the raw hardware captures, which carry site details. Where
  they exist, they sit under `docs/` and are excluded locally in
  `.git/info/exclude`.
