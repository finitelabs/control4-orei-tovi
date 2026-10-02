# <span style="color:#D03B34">Changelog</span>

<!--
Template for a new release entry (copy below the heading, fill in, uncomment):

## v[Version] - YYYY-MM-DD

### Added
- Added

### Fixed
- Fixed

### Changed
- Changed

### Removed
- Removed
-->

## Unreleased

### Added

- Added the OREI ToVi Matrix driver for the X4UH-CB controller, with the control
  method (Telnet over the network or the controller's RS-232 port) chosen in the
  `Control Method` property.
- Added matrix switching through the Control4 AV switch proxy, with separate
  video and audio legs, `Audio Follows Video`, the USB, IR, RS-232, and CEC
  follow-video options, and a `Room Off Action` choice, in seven driver sizes
  from 4x4 to 128x128 (one `.c4z` each).
- Added IR and RS-232 connections for every encoder and decoder, so IR and
  serial device drivers control equipment through the endpoints, including IR
  hold, alternate toggle codes, repeat counts, the bound driver's serial
  settings, and optional two-way serial over the network.
- Added endpoint health monitoring with per-endpoint Online, Offline, and
  Offline Alert events, a configurable alert delay and repeat, and variables and
  conditionals for online state, offline minutes, input signal, display
  connection, and current source.
- Added programming commands for routing, decoder output, mute, resolution,
  mode, and on-screen ID, display power over CEC, raw CEC, IR, and serial,
  relays, IO and GPIO outputs, identify and reboot, EDID copy, encoder audio
  input, video-wall presets, routing presets saved in the driver, and raw API
  commands.
