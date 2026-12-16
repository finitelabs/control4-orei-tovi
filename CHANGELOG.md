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

## v20261216 - 2026-12-16

### Added

- Added the OREI ToVi Matrix driver, which controls a whole OREI ToVi AV-over-IP
  system through its controller over the network or RS-232
- Added native Control4 matrix switching with separate video and audio, and a
  choice of what room off does
- Added settings to have audio, USB, IR, RS-232 and CEC follow video
- Added seven driver sizes from 4x4 to 128x128
- Added IR and RS-232 connections for every encoder and decoder, so Control4 IR
  and serial drivers control equipment through them and serial drivers get the
  device's replies, with source changes going ahead of their commands
- Added endpoint health monitoring, with Endpoint Offline, Endpoint Online and
  Endpoint Offline Alert events, signal and display events, and conditionals
  that name the endpoint
- Added programming commands for routing, decoder output, resolution and mode,
  CEC, IR and serial, relays and IO, identify, reboot, EDID copy, and video wall
  and routing presets
- Added automatic driver updates
  <!-- #ifdef DRIVERCENTRAL -->
- Added a Support Code property, Cloud Monitoring and a Diagnostics Snapshot
  action
  <!-- #endif -->
