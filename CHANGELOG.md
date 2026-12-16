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

- Added the OREI ToVi Matrix driver, which controls a whole OREI ToVi AV-over-IP
  system through its controller over the network or RS-232
- Added native Control4 matrix switching with separate video and audio, and a
  choice of what room off does
- Added settings to have audio, USB, IR, RS-232 and CEC follow video
- Added seven driver sizes from 4x4 to 128x128
- Added IR and RS-232 connections for every encoder and decoder, so Control4 IR
  and serial drivers control equipment through them, and a Two-Way setting that
  returns a serial device's replies, chosen by the driver on controller firmware
  where only one way works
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

<!-- #ifdef OSS -->

### Fixed

- Fixed the Prerelease Update Channel installing an older release when a newer
  beta was out.
- Fixed Update Drivers going back to an older release after Update Channel was
  set to Production.
- Fixed a failed driver update leaving the driver file empty or cut short. The
  old driver file now stays in place.

<!-- #endif -->
