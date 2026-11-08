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

- Initial release.
- Control for OREI ToVi AV-over-IP systems (X4UH-CB controller, X4UH-UC-ETX
  encoders, X4UH-KVM-ERX decoders). One driver controls the whole system over
  the network (Telnet) or the controller's RS-232 port.
- Native Control4 matrix switching (AV switch proxy): room source selection with
  separate video and audio, Audio/USB/IR/RS-232/CEC Follows Video, and a choice
  of what room off does.
- Seven driver sizes, from 4x4 to 128x128, one `.c4z` each.
- IR and RS-232 connections for every encoder and decoder, so Control4 IR and
  serial device drivers control equipment through the endpoints. RS-232
  pass-through is send-only.
- Endpoint health monitoring with one fixed set of variables, events, and
  conditionals for any number of endpoints: Endpoint Offline, Endpoint Online,
  Endpoint Offline Alert, and signal and display events that name their endpoint
  through the conditionals.
- Programming commands for routing, decoder output, resolution, and mode, CEC
  display power, raw CEC, IR, and serial, relays and IO, identify, reboot, EDID
  copy, and video-wall and routing presets.
- Automatic driver updates via GitHub or DriverCentral.
  <!-- #ifdef DRIVERCENTRAL -->
- Added a `Support Code` property to the OREI ToVi Matrix driver. A code from
  Finite Labs support opens the driver's Lua tab in Composer for an hour; leave
  it blank otherwise.
- Added a `Cloud Monitoring` property, Enabled by default, and a
  `Diagnostics Snapshot` action to the driver. Cloud Monitoring sends Finite
  Labs an hourly report of the driver's memory use and a report of each error it
  hits; the documentation says what they hold.
- The driver needs an active DriverCentral license or trial. Five minutes
  without one, it disconnects from the controller and Driver Status reads
  `No active license`; a license reconnects it at once.
  <!-- #endif -->

### Changed

- Changed Log Level in the DriverCentral build to stop at `4 - Debug`:
  `5 - Trace` and `6 - Ultra` are offered only while a Support Code from Finite
  Labs support has the Lua tab open, and a driver set to either goes back to
  `4 - Debug`.
