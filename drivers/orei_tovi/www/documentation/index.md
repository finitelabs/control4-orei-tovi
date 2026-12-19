<!-- Copyright 2026 Finite Labs, LLC. Licensed under the GNU AGPL-3.0. -->

<style>
@media print {
   .noprint {
      visibility: hidden;
      display: none;
   }
   * {
        -webkit-print-color-adjust: exact;
        print-color-adjust: exact;
    }
}
</style>

<img alt="OREI ToVi Matrix" src="./images/header.png" width="500"/>

______________________________________________________________________

# <span style="color:#D03B34">Overview</span>

> DISCLAIMER: This software is neither affiliated with nor endorsed by either
> Control4 or OREI.

Integrate an [OREI ToVi](https://www.orei.com) AV-over-IP system (X4UH series)
into Control4. One driver talks to the X4UH-CB controller, over the network or
its RS-232 port, and turns the whole system into a Control4 matrix switch: each
encoder is a source input and each decoder an output, so rooms switch sources
the way they would on any Control4 matrix.

The same driver gives every encoder and decoder its own IR and RS-232
connections. Bind an IR or serial TV, projector, or Apple TV driver to them and
the driver sends that device's codes out of the endpoint's IR emitter port or
RS-232 port. It also watches every endpoint's health and exposes it to
programming, so you can, for example, power-cycle a decoder's PoE switch port
when it has been offline for five minutes.

# <span style="color:#D03B34">Index</span>

<div style="font-size: small">

- [System Requirements](#system-requirements)
- [Features](#features)
- [Compatibility](#compatibility)
- [Installer Setup](#installer-setup)
  <!-- #ifdef DRIVERCENTRAL -->
  - [DriverCentral Cloud Setup](#drivercentral-cloud-setup)
  <!-- #endif -->
  - [Driver Sizes](#driver-sizes)
  - [Driver Installation](#driver-installation)
  - [Preparing the Video Network](#preparing-the-video-network)
  - [Connecting to the Controller](#connecting-to-the-controller)
  - [Rooms and Sources](#rooms-and-sources)
  - [IR and RS-232 Pass-Through](#ir-and-rs-232-pass-through)
  - [Driver Setup](#driver-setup)
    - [Driver Properties](#driver-properties)
      - [Cloud Settings](#cloud-settings)
      - [Driver Settings](#driver-settings)
      - [Controller Settings](#controller-settings)
      - [Routing Settings](#routing-settings)
      - [Monitoring Settings](#monitoring-settings)
      - [Pass-Through Settings](#pass-through-settings)
    - [Driver Actions](#driver-actions)
  - [Connections](#connections)
- [Programming](#programming)
  - [Variables](#variables)
  - [Events](#events)
  - [Conditionals](#conditionals)
  - [Commands](#commands)
  - [Example: Power-Cycling an Offline Decoder](#example-power-cycling-an-offline-decoder)
  <!-- #ifdef DRIVERCENTRAL -->
- [Developer Information](#developer-information)
  <!-- #endif -->
- [Support](#support)
- [Changelog](#changelog)

</div>

# <span style="color:#D03B34">System Requirements</span>

- Control4 OS 3.3+
- An OREI ToVi X4UH-CB controller with its encoders and decoders already added
  to it (OREI's web interface or app)
- Either network access from the Control4 controller to the X4UH-CB control LAN
  port (`02_CTRL`) with Telnet enabled, or a Control4 RS-232 port wired to the
  X4UH-CB rear RS-232 port
- A network switch for the encoders and decoders with jumbo frames and IGMP
  snooping turned on (see
  [Preparing the Video Network](#preparing-the-video-network))

# <span style="color:#D03B34">Features</span>

- One driver for the whole system, with the control method (network or RS-232)
  chosen in a property
- Native Control4 matrix switching: encoders are source inputs and decoders are
  outputs, so room source selection, room off, and the Connections tab work as
  they do for any matrix, in sizes from 4x4 to 128x128
- Separate video and audio switching, with properties to have audio, USB (KVM),
  IR, RS-232, and CEC follow video
- A choice of what room off does: turn the decoder's output off, disconnect the
  source, or leave it connected
- IR and RS-232 connections for every encoder and decoder, so IR and serial
  device drivers control equipment through the endpoints, including
  hold-to-repeat and alternate toggle codes. RS-232 pass-through is two-way:
  what a device sends back reaches its driver.
- Endpoint health monitoring with one fixed set of events and conditionals for
  any number of endpoints: Endpoint Offline, Endpoint Online, and Endpoint
  Offline Alert events with a configurable alert delay and repeat, input signal
  and display events, and conditionals that name the endpoint an event is about
  or test whether any endpoint is online
- Programming commands for the rest of the system: routing any signal, decoder
  output, mute, resolution, and mode, display power over CEC, raw CEC, IR, and
  serial, relays, IO and GPIO outputs, endpoint identify and reboot, EDID copy,
  video-wall presets, and routing presets saved in the driver
- Route changes made outside Control4 (OREI's web interface, app, or front
  panel) are picked up by the status polls and shown in Control4

# <span style="color:#D03B34">Compatibility</span>

This driver works with the OREI ToVi X4UH models below. It has been tested with
controller firmware 1.10.01 and 1.10.03.

<div style="font-size: small">

| Model        | Type                           |
| ------------ | ------------------------------ |
| X4UH-CB      | ToVi controller                |
| X4UH-KVM-ETX | ToVi encoder (transmitter/KVM) |
| X4UH-KVM-ERX | ToVi decoder (receiver/KVM)    |

</div>

The X4UH-UC-ETX encoder has not been tried with the driver yet.

# <span style="color:#D03B34">Installer Setup</span>

> ⚠️ Add a **_single_** driver per X4UH-CB controller. Do not add a driver per
> encoder or decoder: every endpoint is part of the one driver.

<!-- #ifdef DRIVERCENTRAL -->

## DriverCentral Cloud Setup

> If you already have the
> [DriverCentral Cloud driver](https://drivercentral.io/platforms/control4-drivers/utility/drivercentral-cloud-driver/)
> installed in your project you can continue to
> [Driver Installation](#driver-installation).

This driver relies on the DriverCentral Cloud driver to manage licensing and
automatic updates. If you are new to using DriverCentral you can refer to their
[Cloud Driver](https://help.drivercentral.io/407519-Cloud-Driver) documentation
for setting it up.

<!-- #endif -->

## Driver Sizes

Control4 matrix drivers have a fixed number of room connections, so the driver
comes in sizes. Every size has the same features; the size sets which encoder
and decoder IDs have connections for room source selection:

<div style="font-size: small">

| Size    | File                    | Encoder IDs | Decoder IDs |
| ------- | ----------------------- | ----------- | ----------- |
| 4x4     | `orei_tovi_4x4.c4z`     | 1 - 4       | 1 - 4       |
| 8x8     | `orei_tovi_8x8.c4z`     | 1 - 8       | 1 - 8       |
| 16x16   | `orei_tovi_16x16.c4z`   | 1 - 16      | 1 - 16      |
| 32x32   | `orei_tovi_32x32.c4z`   | 1 - 32      | 1 - 32      |
| 64x64   | `orei_tovi_64x64.c4z`   | 1 - 64      | 1 - 64      |
| 64x128  | `orei_tovi_64x128.c4z`  | 1 - 64      | 1 - 128     |
| 128x128 | `orei_tovi_128x128.c4z` | 1 - 128     | 1 - 128     |

</div>

Choose the smallest size that covers the highest encoder ID and the highest
decoder ID in the system. The IDs are shown in OREI's web interface, or by the
[Print Endpoint Report](#print-endpoint-report) action. Endpoints with higher
IDs still get IR and RS-232 connections and appear in programming, but cannot be
selected as room sources or outputs; renumber them in OREI's web interface, or
use a larger size.

> **Note:** A driver cannot change size in place. Moving to a larger size means
> adding the larger driver and making its connections and programming again.

## Driver Installation

<!-- #ifdef DRIVERCENTRAL -->

1. Download the latest `control4-orei-tovi.zip` from
   [DriverCentral](https://drivercentral.io/platforms/control4-drivers/audio-video/orei-tovi).

1. Extract and
   [install](https://www.control4.com/help/c4/software/cpro/dealer-composer-help/content/composerpro_userguide/adding_drivers_manually.htm)
   the `.c4z` file for the system's size (see [Driver Sizes](#driver-sizes)).

1. Use the "Search" tab to find the "OREI ToVi Matrix" driver of that size and
   add it to your project.

1. Select the newly added driver in the "System Design" tab. You will notice
   that the `Cloud Status` reflects the license state. If you have purchased a
   license it will show `License Activated`, otherwise `Trial Running` and
   remaining trial duration.

1. You can refresh license status by selecting the "DriverCentral Cloud" driver
   in the "System Design" tab and perform the "Check Drivers" action.
   <br><img alt="Check Drivers" src="./images/check-drivers.png" width="300"/>

1. Connect the driver to the controller as described in
   [Connecting to the Controller](#connecting-to-the-controller).

<!-- #else -->

1. Download the latest `control4-orei-tovi.zip` from
   [Github](https://github.com/finitelabs/control4-orei-tovi/releases/latest).

1. Extract and
   [install](https://www.control4.com/help/c4/software/cpro/dealer-composer-help/content/composerpro_userguide/adding_drivers_manually.htm)
   the `.c4z` file for the system's size (see [Driver Sizes](#driver-sizes)).

1. Use the "Search" tab to find the "OREI ToVi Matrix" driver of that size and
   add it to your project.

1. Connect the driver to the controller as described in
   [Connecting to the Controller](#connecting-to-the-controller).

<!-- #endif -->

## Preparing the Video Network

The encoders send video as multicast, in jumbo frames. The switch the encoders
and decoders are plugged into needs two settings for it:

- **Jumbo frames** on. Without them a display shows only the ToVi screen, even
  though the driver and the controller report the route as made.
- **IGMP snooping** on for the network (VLAN) the encoders and decoders are on,
  with one IGMP querier on that network. Without it every encoder's video goes
  out of every port of the switch. That can overload the X4UH-CB's video LAN
  port (`01_POE`), and endpoints then go offline and come back over and over.

If both of the X4UH-CB's network ports (`01_POE` and `02_CTRL`) are plugged into
the same switch, turn BPDU guard and loop protection off on those two switch
ports, even if they are on different VLANs. The X4UH-CB can make a network loop
while it starts, and a switch that guards against loops then shuts one of the
ports down. After a power cut every encoder and decoder stays offline until that
port is turned on again in the switch.

These are the switch's settings, not the driver's.

## Connecting to the Controller

**Over the network** (recommended):

1. Give the X4UH-CB control LAN port (`02_CTRL`) a fixed address, either a DHCP
   reservation or a static IP set in OREI's web interface.

1. Leave [`Control Method`](#control-method--network--serial-) set to `Network`,
   enter the address in [`IP Address`](#ip-address), and leave
   [`Port`](#port--1---65535-default-23-) at `23` unless you have changed the
   controller's Telnet port.

**Over RS-232:**

1. Wire a Control4 serial port to the X4UH-CB rear RS-232 port: the Control4
   port's transmit to `RX`, its receive to `TX`, and ground to `G`. On a CORE
   1's 3.5 mm serial jack the tip transmits, the ring receives, and the sleeve
   is ground. The controller's port runs at 57600 baud, 8 data bits, no parity,
   1 stop bit.

1. Set [`Control Method`](#control-method--network--serial-) to `Serial`.

1. In the "Connections" tab, bind the driver's **Controller RS-232** connection
   to the Control4 serial port.

Within a few seconds [`Driver Status`](#driver-status-read-only) shows
`Connected` and [`Endpoints`](#endpoints-read-only) shows how many encoders and
decoders the controller reported. The driver then creates each endpoint's IR and
RS-232 connections, adds it to the programming lists, and reads its name from
the controller one endpoint at a time. On a large system reading every name can
take a minute or two. This runs in the background, and the driver keeps working
while it does. If the status does not reach `Connected`, set
[`Log Mode`](#log-mode--off--print--log--print-and-log-) to `Print` and check
the Lua output window.

> ⚠️ The X4UH-CB has one command line, shared by every Telnet, SSH, and RS-232
> client connected to it. While this driver is in use, close every other Telnet
> or SSH session to the controller and make sure nothing else sends it commands,
> including on its rear RS-232 port. A second client garbles the driver's
> commands and replies, and while the driver is passing a serial command through
> (see [IR and RS-232 Pass-Through](#ir-and-rs-232-pass-through)) the controller
> executes nothing another client sends. OREI's web interface makes its changes
> on the same command line; the driver passes over what they print, so you can
> use it while the driver is connected.

If it does not connect, look up the text under
[`Driver Status`](#driver-status-read-only).

## Rooms and Sources

The driver's matrix connections are named after the OREI endpoint IDs: **Encoder
3** is the encoder the controller lists as `ENC 003`, and **Decoder 5** is
`DEC 005`. Check the IDs in OREI's web interface or with the
[Print Endpoint Report](#print-endpoint-report) action, which also lists each
endpoint's name.

1. In the "Connections" tab, select the driver and open its "AV" connections.

1. Bind each **Encoder** input to the source device plugged into that encoder,
   such as an Apple TV or cable box.

1. Bind each **Decoder** output to the display or AV receiver plugged into that
   decoder.

1. Refresh navigators. Rooms now list the sources they can reach, and selecting
   one switches the decoder to that encoder.

When a room is turned off, the decoder follows
[`Room Off Action`](#room-off-action--turn-off-decoder-output--disconnect-source--leave-connected-).
With the default, the decoder's HDMI output is turned off and comes back on the
next time the room selects a source.

## IR and RS-232 Pass-Through

Every encoder and decoder has an **IR** connection (its IR emitter port) and an
**RS-232** connection (its serial port), for example **Decoder 2 IR** and
**Decoder 2 RS-232**. They appear once the driver has discovered the endpoint.

- To control a TV or projector at a display, bind its IR or serial driver to the
  decoder's **IR** or **RS-232** connection.
- To control a source in the rack, such as an Apple TV with an IR driver, bind
  its driver to the **IR** connection of the encoder it is plugged into.

The device driver's IR codes, including hold-to-repeat and alternate toggle
codes, are sent out of the endpoint's emitter port. A held button repeats the
code until it is released, for up to 15 seconds. A code that cannot be sent, for
example one of more than 390 Pronto words or one for an endpoint that is
offline, is logged as a warning with the name of the connection.

The controller answers a short IR code at once, but takes three seconds over a
code of more than 16 on/off pairs, which includes most TVs' codes and most codes
that repeat, and runs no other command meanwhile. The code itself leaves the
emitter right away. A held button on such a code repeats about every three
seconds, and a source change or another code asked meanwhile waits its turn.

An encoder's or decoder's RS-232 terminals are `TX`, ground and `RX`, from left
to right. Ground is the middle one, not the last. Wire the device's receive to
`TX` and its transmit to `RX`.

For serial, the driver applies the device driver's serial settings (baud rate,
data bits, parity, and stop bits) to the endpoint's RS-232 port when you bind
it, or once the endpoint is back online if it was offline then.

With [`Serial Pass-Through`](#serial-pass-through--two-way--send-only-) set to
`Two-Way`, the default, each command the device driver sends goes out through
the controller's serial guest mode, and what the device sends back within
[`Serial Reply Wait (Milliseconds)`](#serial-reply-wait-milliseconds--200---5000-default-1000-)
reaches the device driver, so it can read the device's power state and other
feedback. Commands sent close together share one turn in guest mode. While a
turn lasts, about two seconds with the default wait, the controller executes no
other command. A source change goes ahead of serial commands that are waiting.
One asked during a turn ends it once the device has answered, or a third of a
second after the command for a device that does not answer, and is usually made
within a second. A status poll that waited for a turn goes before the next one.
Replies come back only after a command: a report the device sends on its own,
such as a TV turned on with its own remote, is not returned. If the controller
refuses guest mode for an endpoint, its commands go out with no reply, and the
Lua output says so once.

With `Two-Way`, the word `EXITGUEST` also comes out of the port after the device
driver's commands, on a line of its own. A device whose commands end in neither
a carriage return nor a line feed reads it in front of its next command instead,
and can miss that command. Use `Send Only` for such a device.

Set to `Send Only`, a command goes out without waiting for an answer. Use it
also if serial commands hold up source changes too much. Nothing the device
sends back reaches the device driver, so a driver that waits for a reply may
send its command again. A command of more than 64 bytes goes out in pieces, with
a pause of about a tenth of a second between them.

Controller firmware 1.10.01 has no `Send Only`, so serial is always `Two-Way` on
it, and `Serial Pass-Through` is hidden.
[`Controller Firmware`](#controller-firmware-read-only) shows the version.

The [Send Serial](#commands) command goes out the same way. The controller
refuses it, and the Lua output says so, for an endpoint whose RS-232 port has
not been set up, which binding a serial device driver to it does.

## Driver Setup

### Driver Properties

#### Cloud Settings

<!-- #ifdef DRIVERCENTRAL -->

##### Cloud Status (read-only)

Displays the DriverCentral cloud license status. Without an active license,
[`Driver Status`](#driver-status-read-only) reads `No active license`: the
driver disconnects from the X4UH-CB, and rooms, IR and serial stop working
through it until a license is active again. The driver stops once five minutes
pass without a license, and connects again as soon as one is active.

##### Automatic Updates \[ Off | **_On_** \]

Enables or disables automatic driver updates via DriverCentral. Changing it on
any OREI ToVi Matrix driver, of any size, changes it on all of them.

<!-- #else -->

##### Automatic Updates \[ Off | **_On_** \]

Enables or disables automatic driver updates from GitHub releases. Changing it
on any OREI ToVi Matrix driver, of any size, changes it on all of them.

##### Update Channel \[ **_Production_** | Prerelease \]

Sets the update channel for which releases are considered during automatic
updates from GitHub releases. Changing it on any OREI ToVi Matrix driver, of any
size, changes it on all of them.

<!-- #endif -->

#### Driver Settings

##### Driver Status (read-only)

Displays the current status of the driver.

<div style="font-size: small">

| Status                                                   | Meaning                                                                                                                                                                                                                                                                                                                                                                                                 |
| -------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `Connecting...`                                          | The driver is opening the connection.                                                                                                                                                                                                                                                                                                                                                                   |
| `Connected`                                              | The driver is connected to the X4UH-CB.                                                                                                                                                                                                                                                                                                                                                                 |
| `Connected (2 offline)`                                  | Connected, with that many encoders and decoders offline. Run [Print Endpoint Report](#print-endpoint-report) to see which.                                                                                                                                                                                                                                                                              |
| `Enter the controller's IP address`                      | [`IP Address`](#ip-address) is blank. Enter the X4UH-CB's address.                                                                                                                                                                                                                                                                                                                                      |
| `Bind the Controller RS-232 connection to a serial port` | [`Control Method`](#control-method--network--serial-) is `Serial`, and the **Controller RS-232** connection is not bound.                                                                                                                                                                                                                                                                               |
| `Disconnected: ... (retrying)`, `Reconnecting (...)`     | The connection failed or dropped, for the reason shown, and the driver keeps trying. The rows below explain the reasons.                                                                                                                                                                                                                                                                                |
| `Connection timed out`, `Connection failed`              | Nothing answered. Check the IP address, the port, the network, and that Telnet is turned on in the X4UH-CB.                                                                                                                                                                                                                                                                                             |
| `Connection closed by the controller`                    | The controller accepts the connection and then hangs up. Close every other Telnet and SSH session to it, then power-cycle the X4UH-CB.                                                                                                                                                                                                                                                                  |
| `Controller stopped responding`                          | The controller was connected and no longer answers. If it does not connect again by itself, see the next row.                                                                                                                                                                                                                                                                                           |
| `The controller is not answering commands`               | The controller runs nothing it is sent. Over the network, another client may have left it in OREI's serial guest (pass-through) mode; the driver ends that by itself within about three minutes, and if it does not, power-cycle the X4UH-CB. Over RS-232, first check the cable, the **Controller RS-232** binding, and that the rear port is still at 57600 baud, 8 data bits, no parity, 1 stop bit. |

</div>

With [`Log Mode`](#log-mode--off--print--log--print-and-log-) set to `Print`,
the Lua output shows how long each connection lasted and what the controller
sent before it closed.

##### Driver Version (read-only)

Displays the current version of the driver.

<!-- #ifdef DRIVERCENTRAL -->

##### Log Level \[ 0 - Fatal | 1 - Error | 2 - Warning | **_3 - Info_** | 4 - Debug \]

Sets the logging level. Default is `3 - Info`. While a Support Code has
Composer's Lua tab open, it also offers `5 - Trace` and `6 - Ultra`.

<!-- #else -->

##### Log Level \[ 0 - Fatal | 1 - Error | 2 - Warning | **_3 - Info_** | 4 - Debug | 5 - Trace | 6 - Ultra \]

Sets the logging level. Default is `3 - Info`.

<!-- #endif -->

##### Log Mode \[ **_Off_** | Print | Log | Print and Log \]

Sets the logging mode. Default is `Off`. It goes back to `Off` after 3 hours.

<!-- #ifdef DRIVERCENTRAL -->

##### Support Code

Leave it blank unless Finite Labs support gives you a code: for an hour, it
opens Composer's Lua tab to this driver and adds `5 - Trace` and `6 - Ultra` to
Log Level.

##### Cloud Monitoring \[ Disabled | **_Enabled_** \]

When Enabled, the driver sends Finite Labs a short report once an hour, and a
report of each error it hits, at most 10 a minute, so problems in the driver can
be found and fixed. Set it to Disabled to send nothing.

A report holds the controller's MAC address and OS version, the driver's name,
version, device ID and DriverCentral license status, how much memory the driver
uses, and the sizes of its largest internal tables. An error report also holds
the error message and where in the driver it happened. Before a message is sent,
anything in it that looks like a password, token, key, network address or email
address is removed.

<!-- #endif -->

#### Controller Settings

##### Control Method \[ **_Network_** | Serial \]

Selects how the driver reaches the X4UH-CB controller: Telnet over the network,
or the controller's rear RS-232 port through a Control4 serial port bound to the
**Controller RS-232** connection. Default is `Network`.

##### IP Address

Shown only if [`Control Method`](#control-method--network--serial-) is set to
`Network`. Sets the IP address of the X4UH-CB control LAN port (`02_CTRL`).

##### Port \[ 1 - 65535, default: **_23_** \]

Shown only if [`Control Method`](#control-method--network--serial-) is set to
`Network`. Sets the controller's Telnet port.

##### Controller Firmware (read-only)

Displays the X4UH-CB firmware version the controller reports.

##### Endpoints (read-only)

Displays how many encoders and decoders are registered on the controller, and
how many are offline. An endpoint deleted from the controller is still counted,
as offline, until you run [Remove Missing Endpoints](#remove-missing-endpoints).

#### Routing Settings

##### Audio Follows Video \[ **_Yes_** | No \]

Routes the selected encoder's audio to the decoder too when a room selects a
video source. Set to `No` when audio is switched separately. Default is `Yes`.

##### USB Follows Video \[ **_No_** | Yes \]

Routes USB (KVM) between the decoder and the selected encoder when a room
selects a video source. Default is `No`.

##### IR Follows Video \[ **_No_** | Yes \]

Extends IR between the decoder and the selected encoder when a room selects a
video source, so a remote pointed at the display reaches the source. Default is
`No`.

##### RS-232 Follows Video \[ **_No_** | Yes \]

Extends RS-232 between the decoder and the selected encoder when a room selects
a video source. A decoder whose **RS-232** connection has a serial driver bound
is skipped: the controller refuses RS-232 routes to a port set up for serial
pass-through. The port stays set up that way after the serial driver is unbound,
so the decoder is still skipped. Default is `No`.

##### CEC Follows Video \[ **_No_** | Yes \]

Extends CEC between the decoder and the selected encoder when a room selects a
video source. Default is `No`.

##### Room Off Action \[ **_Turn Off Decoder Output_** | Disconnect Source | Leave Connected \]

Selects what happens to a decoder when the room using it turns off.
`Turn Off Decoder Output` turns the decoder's HDMI output off until the room
selects a source again, `Disconnect Source` takes the decoder's video and audio,
and the signals that follow video, off their encoder (a decoder in video-wall
mode keeps its source), and `Leave Connected` changes nothing. With
`Disconnect Source`, signals that do not follow video keep their source. Default
is `Turn Off Decoder Output`.

#### Monitoring Settings

##### Poll Interval (Seconds) \[ 5 - 300, default: **_10_** \]

Sets how often the driver reads the system status, which picks up route changes
made outside Control4 and endpoint health. A decoder switched as a whole outside
Control4 shows after the next poll. One signal switched on its own can take up
to the poll interval times the number of encoders and decoders, about 21 minutes
for 128 of them at the default. [Refresh Status](#refresh-status) reads
everything now. An endpoint is reported offline after two polls in a row find it
offline. When every endpoint drops at once, as when the controller's own network
comes back, the driver waits at least 15 seconds before it reports them.

##### Offline Alert (Minutes) \[ 1 - 1440, default: **_5_** \]

Sets how long an endpoint must stay offline before the
[Endpoint Offline Alert](#events) event fires for it.

##### Offline Alert Repeat (Minutes) \[ 0 - 1440, default: **_0_** \]

Fires the [Endpoint Offline Alert](#events) event again at this interval while
the endpoint stays offline. `0` fires it once per outage.

#### Pass-Through Settings

##### Honor IR Repeat Count \[ **_Yes_** | No \]

Sends each IR code as many times as the device driver's repeat count asks, up to
10 or as many as fit in one controller command. The copies go out back to back,
as a remote sends them. Set to `No` if codes register twice. Default is `Yes`.

##### Serial Pass-Through \[ **_Two-Way_** | Send Only \]

Selects how serial device drivers' commands reach their endpoints. `Two-Way`
returns the device's replies. `Send Only` does not, but holds up source changes
less. Hidden on controller firmware 1.10.01, which has only `Two-Way`. See
[IR and RS-232 Pass-Through](#ir-and-rs-232-pass-through). Default is `Two-Way`.

##### Serial Reply Wait (Milliseconds) \[ 200 - 5000, default: **_1000_** \]

Shown only when serial is `Two-Way`. Sets how long the driver listens for a
device's reply after each command. A longer wait catches slower replies, and
holds status polls and other commands up for longer. While a source change
waits, the driver listens only a third of a second for a device that has not
answered, whatever this is set to, and a later reply is lost.

### Driver Actions

<!-- #ifndef DRIVERCENTRAL -->

#### Update Drivers

Trigger the driver to update from the latest release on GitHub, regardless of
the current version.

<!-- #endif -->

#### Reconnect

Closes the session with the controller and connects again.

#### Refresh Status

Reads the system status and every endpoint's details now, instead of waiting for
the next poll.

#### Print Endpoint Report

Prints every encoder and decoder to the Lua output window with its ID, name,
model, address, firmware, online state, and whether it has a signal or a
display. For decoders it also shows the sources and the mode.

#### Remove Missing Endpoints

> ⚠️ Bindings to a removed endpoint's IR and RS-232 connections are deleted with
> it.

Removes every endpoint the controller no longer reports, with its IR and RS-232
connections, and takes it out of the [conditionals'](#conditionals) endpoint
lists. Programming that chose it from a list stays, but that conditional is
false from then on. Its events that have not fired yet are dropped, and if the
removed endpoints were the only ones offline, All Endpoints Online fires. Use it
after taking an encoder or decoder out of the system. An endpoint that is only
offline is still reported and is kept.

**Parameters:**

- **Are You Sure?** \[ **_No_** | Yes \] - Confirmation to remove the missing
  endpoints.

#### Reset Driver

> ⚠️ This will remove every endpoint's IR and RS-232 connections and delete any
> bindings to them.

Forgets the whole system and the saved routing presets, returns the settings to
their defaults, then reconnects and discovers the endpoints from scratch. The
controller's address and Control Method stay, and so do the update settings,
which every OREI ToVi Matrix driver in the project shares. The **Encoder** and
**Decoder** AV connections and the **Controller RS-232** connection stay bound.
The [conditionals'](#conditionals) endpoint lists are empty until the endpoints
are discovered again.

<!-- #ifdef DRIVERCENTRAL -->

It also turns Cloud Monitoring back on, as a fresh install has it.

<!-- #endif -->

**Parameters:**

- **Are You Sure?** \[ **_No_** | Yes \] - Confirmation to reset the driver.

<!-- #ifdef DRIVERCENTRAL -->

#### Diagnostics Snapshot

Prints a report in the Lua output, and sends it to Finite Labs only while Cloud
Monitoring is Enabled.

<!-- #endif -->

## Connections

### AV Switch (provider)

The matrix switch proxy that rooms use for source selection. It is created with
the driver and needs no setup.

### Encoder 1 to Encoder N (consumer)

One per encoder ID, up to the driver's size. Bind each to the source device
plugged into that encoder.

### Decoder 1 to Decoder N (provider)

One per decoder ID, up to the driver's size. Bind each to the display or
receiver plugged into that decoder.

### Controller RS-232 (consumer)

Bind it to a Control4 serial port wired to the X4UH-CB rear RS-232 port when
[`Control Method`](#control-method--network--serial-) is `Serial`.

### Encoder / Decoder IR (provider, dynamic)

One per discovered endpoint, of class `IR_OUT`, for example **Decoder 2 IR**.
Bind IR device drivers to it. See
[IR and RS-232 Pass-Through](#ir-and-rs-232-pass-through).

### Encoder / Decoder RS-232 (provider, dynamic)

One per discovered endpoint, of class `RS_232`, for example **Decoder 2
RS-232**. Bind serial device drivers to it. See
[IR and RS-232 Pass-Through](#ir-and-rs-232-pass-through).

# <span style="color:#D03B34">Programming</span>

The driver's programming is one fixed set, the same for every driver size and
any number of endpoints: two variables, eight events, and six conditionals.
Three of the conditionals have a list of every discovered encoder and decoder,
shown as `Decoder 3 - Living Room` with the name from the controller.

An event cannot say which endpoint it is about. The endpoint events (Endpoint
Offline, Endpoint Online, Endpoint Offline Alert, Encoder Signal Changed, and
Decoder Display Changed) therefore fire once for each endpoint that changed, and
the [Event endpoint](#conditionals) conditionals tell programming which endpoint
that was. When several endpoints change at once, their events fire one at a
time, in the order the changes were seen, a quarter of a second apart.

On a large system such a run of events can last a minute, and an endpoint can
change again before its event's turn comes. The driver then drops the event
instead of firing it late:

- An endpoint that comes back online before its Endpoint Offline has fired gets
  neither that event nor an Endpoint Online. One that goes offline again before
  its Endpoint Online has fired gets neither that event nor another Endpoint
  Offline.
- An Endpoint Offline Alert still waiting when its endpoint comes back online is
  dropped. The Endpoint Online fires as usual.
- A signal or display that changes back before its event has fired gets no event
  either way.
- All Endpoints Online is dropped if an endpoint is offline again by its turn,
  and fires once that endpoint is back.

An endpoint event therefore fires only while its endpoint is still as the event
reports, as far as the driver's polls have seen. Events still waiting when the
driver is updated or the Control4 controller restarts fire once the driver is
running again.

> **Note:** In programming under an endpoint event, test the **Event endpoint**,
> **Event endpoint's input signal**, and **Event endpoint's display**
> conditionals before any Delay. They hold what the most recent endpoint event
> was about, which after a delay may be a later event's endpoint.

## Variables

<div style="font-size: small">

| Variable            | Type    | Description                                                |
| ------------------- | ------- | ---------------------------------------------------------- |
| `Controller Online` | Boolean | Whether the driver is connected to the X4UH-CB controller. |
| `Offline Endpoints` | Number  | How many encoders and decoders are offline.                |

</div>

## Events

<div style="font-size: small">

| Event                   | Description                                                                                                                                                                                                                                     |
| ----------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Controller Connected    | Fires when the driver connects to the X4UH-CB controller.                                                                                                                                                                                       |
| Controller Disconnected | Fires when the driver loses its connection to the controller.                                                                                                                                                                                   |
| Endpoint Offline        | Fires once for each encoder or decoder that goes offline.                                                                                                                                                                                       |
| Endpoint Online         | Fires once for each encoder or decoder that comes back online.                                                                                                                                                                                  |
| Endpoint Offline Alert  | Fires for each encoder or decoder that has been offline for [`Offline Alert (Minutes)`](#offline-alert-minutes--1---1440-default-5-), and again at each [`Offline Alert Repeat (Minutes)`](#offline-alert-repeat-minutes--0---1440-default-0-). |
| Encoder Signal Changed  | Fires when an encoder loses or detects its input signal.                                                                                                                                                                                        |
| Decoder Display Changed | Fires when a decoder loses or detects its display (HDMI hot-plug).                                                                                                                                                                              |
| All Endpoints Online    | Fires when every encoder and decoder is back online after an outage, after the last Endpoint Online.                                                                                                                                            |

</div>

> **Note:** After the driver reboots an endpoint with the
> [Reboot Endpoint](#commands) command, its Endpoint Offline and Endpoint
> Offline Alert events are held back for three minutes, so the reboot does not
> trigger outage programming, and no Endpoint Online fires when it returns in
> that time. If the endpoint is still offline after that, its Endpoint Offline
> fires then, and its Endpoint Offline Alert once it is due.

## Conditionals

<div style="font-size: small">

| Conditional                   | Values                                     | Description                                                                                                                                                                                                 |
| ----------------------------- | ------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Controller connection         | Connected / Disconnected                   | Whether the driver is connected to the controller.                                                                                                                                                          |
| Event endpoint                | is / is not, and an endpoint from the list | Whether the most recent endpoint event was about the chosen endpoint.                                                                                                                                       |
| Event endpoint's input signal | Present / Absent                           | After Encoder Signal Changed, whether that encoder's input signal is now present. After any other endpoint event, neither value is true; All Endpoints Online and the controller events leave it as it was. |
| Event endpoint's display      | Connected / Disconnected                   | After Decoder Display Changed, whether that decoder's display is now connected. After any other endpoint event, neither value is true; All Endpoints Online and the controller events leave it as it was.   |
| Endpoint is online            | An endpoint from the list                  | Whether the chosen endpoint is online now.                                                                                                                                                                  |
| Endpoint is offline           | An endpoint from the list                  | Whether the chosen endpoint is offline now.                                                                                                                                                                 |

</div>

The lists follow the system: an endpoint is listed within about ten seconds of
being discovered, and by its name, or a new name, within about ten seconds of
the driver reading it. [Remove Missing Endpoints](#remove-missing-endpoints)
takes an endpoint out at once. A chosen item is matched by its `Decoder 3` part
only, so programming keeps working when an endpoint is renamed, or is chosen
before its name has been read. An item whose endpoint has been removed is false
in every conditional, with "is not" too. If the most recent endpoint event was
about a removed endpoint, neither value of the input signal and display
conditionals is true until the next endpoint event.

## Commands

Encoder and decoder parameters are lists of the discovered endpoints, shown as
`Decoder 3 - Living Room` with the name from the controller.

<div style="font-size: small">

| Command                 | Parameters                              | Description                                                                                                                                                                                                                                           |
| ----------------------- | --------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Route                   | Decoder, Encoder, Signal                | Routes an encoder, or `No Source`, to a decoder or to `All Decoders`. Signal is `Video and Audio`, `Video`, `Audio`, `All Signals` (every signal of the decoder), `USB`, `IR`, `RS-232`, or `CEC`.                                                    |
| Decoder Output          | Decoder, State (`On` / `Off`)           | Turns the decoder's HDMI output on or off, picture and sound.                                                                                                                                                                                         |
| Decoder Mute            | Decoder, State (`On` / `Off`)           | Blanks the decoder's picture (`On`) or shows it again (`Off`). The sound keeps playing; to stop only the sound, use Route with `No Source` and `Audio`.                                                                                               |
| Decoder Resolution      | Decoder, Resolution                     | Sets the decoder's output resolution, or `Bypass` to pass the source through.                                                                                                                                                                         |
| Decoder Mode            | Decoder, Mode (`Matrix` / `Video Wall`) | Switches a decoder that is in a video wall, set up in OREI's web interface, between matrix and video-wall mode. In video-wall mode it shows the wall's source, and rooms do not switch it. The controller refuses `Video Wall` for any other decoder. |
| Decoder On Screen ID    | Decoder, State (`On` / `Off`)           | Shows or hides the decoder's on-screen ID.                                                                                                                                                                                                            |
| Display Power           | Decoder, State (`On` / `Off`)           | Turns the display on the decoder on or off over CEC. Control4 does not learn of the change, so where the display has its own Control4 driver, use that instead.                                                                                       |
| Send CEC                | Endpoint, Hex Bytes                     | Sends a raw CEC frame, for example `40 04`.                                                                                                                                                                                                           |
| Send IR                 | Endpoint, Pronto Code                   | Sends a Pronto hex IR code out of the endpoint's emitter port.                                                                                                                                                                                        |
| Send Serial             | Endpoint, Format (`Text` / `Hex`), Data | Sends data out of the endpoint's RS-232 port. Text accepts `\r`, `\n`, `\t`, `\\`, `\xHH` (hex) and `\DDD` (decimal, 0 to 255) escapes. It goes out as serial pass-through does; in `Two-Way`, a reply goes to the driver bound to that port, if any. |
| Set Relay               | Endpoint, Relay (`1` / `2`), State      | Opens or closes one of the endpoint's relays.                                                                                                                                                                                                         |
| Set IO Output           | Endpoint, IO (`1` / `2`), Level         | Sets one of the endpoint's IO outputs low or high.                                                                                                                                                                                                    |
| Set Controller GPIO     | GPIO (`1` - `4`), Level                 | Sets one of the X4UH-CB's GPIO outputs low or high.                                                                                                                                                                                                   |
| Identify Endpoint       | Endpoint                                | Flashes the endpoint's LED for 90 seconds.                                                                                                                                                                                                            |
| Reboot Endpoint         | Endpoint                                | Reboots the endpoint.                                                                                                                                                                                                                                 |
| Copy EDID               | Encoder, Decoder                        | Copies the EDID of the display on the decoder to the encoder. The encoder's source reads it again, so its signal can drop for a few seconds and fire Encoder Signal Changed.                                                                          |
| Encoder Audio Input     | Encoder, Input (`HDMI` / `Analog`)      | Selects the encoder's audio input.                                                                                                                                                                                                                    |
| Apply Video Wall Preset | Wall (`1` - `9`), Preset (`1` - `9`)    | Applies a video-wall preset configured in OREI's web interface.                                                                                                                                                                                       |
| Save Routing Preset     | Preset (`1` - `99`)                     | Saves every decoder's current video and audio routes in the driver.                                                                                                                                                                                   |
| Recall Routing Preset   | Preset (`1` - `99`)                     | Restores the routes saved in a preset.                                                                                                                                                                                                                |
| Send Raw Command        | Command                                 | Sends a command from the OREI API reference and prints the reply to the Lua output. Commands that reset, re-address, or disconnect the system, or that enter or leave serial guest mode, are refused.                                                 |
| Refresh Status          |                                         | Reads the system status now.                                                                                                                                                                                                                          |
| Reconnect               |                                         | Reconnects to the controller.                                                                                                                                                                                                                         |
| Print Endpoint Report   |                                         | Prints the endpoint report to the Lua output window.                                                                                                                                                                                                  |

</div>

## Example: Power-Cycling an Offline Decoder

Decoders powered over PoE can usually be recovered by cycling power on their
switch port. With a Control4 driver for your PoE switch in the project:

1. Set [`Offline Alert (Minutes)`](#offline-alert-minutes--1---1440-default-5-)
   to how long a decoder may stay offline before its port is cycled.

1. In the "Programming" tab, select the driver and its **Endpoint Offline
   Alert** event.

1. Add the driver's **Event endpoint** conditional, leave it at "is", and choose
   the decoder, for example **Decoder 3 - Office**.

1. Under that conditional, add the PoE switch driver's power-cycle command for
   the port the decoder is plugged into, port 3 here.

1. Add one such conditional, with its own port, for each decoder under the same
   event.

The script then reads:

```
When OREI ToVi Endpoint Offline Alert
    If OREI ToVi event endpoint is Decoder 3 - Office
        Power-cycle PoE port 3
    If OREI ToVi event endpoint is Decoder 4 - Kitchen
        Power-cycle PoE port 4
```

An alert that is still waiting to fire when the driver sees the decoder back
online is dropped, so a decoder that has recovered is not cycled.

Optionally set
[`Offline Alert Repeat (Minutes)`](#offline-alert-repeat-minutes--0---1440-default-0-)
so the cycle is retried while the decoder stays offline, and put a notification
under **Endpoint Online**, with the same conditional, for when it recovers.

<!-- #ifdef DRIVERCENTRAL -->

# <span style="color:#D03B34">Developer Information</span>

<p align="center">
<img alt="Finite Labs" src="./images/finite-labs-logo.png" width="400"/>
</p>

Copyright © 2026 Finite Labs LLC

All information contained herein is, and remains the property of Finite Labs LLC
and its suppliers, if any. The intellectual and technical concepts contained
herein are proprietary to Finite Labs LLC and its suppliers and may be covered
by U.S. and Foreign Patents, patents in process, and are protected by trade
secret or copyright law. Dissemination of this information or reproduction of
this material is strictly forbidden unless prior written permission is obtained
from Finite Labs LLC. For the latest information, please visit
https://drivercentral.io/platforms/control4-drivers/audio-video/orei-tovi

<!-- #endif -->

# <span style="color:#D03B34">Support</span>

<!-- #ifdef DRIVERCENTRAL -->

If you have any questions or issues integrating this driver with Control4, you
can contact us at [%%SUPPORT_EMAIL%%](mailto:__SUPPORT_EMAIL__) or call/text us
at [%%SUPPORT_PHONE%%](tel:__SUPPORT_PHONE__).

<!-- #else -->

If you have any questions or issues integrating this driver with Control4, you
can file an issue on GitHub:

https://github.com/finitelabs/control4-orei-tovi/issues/new

<a href="https://www.buymeacoffee.com/derek.miller" target="_blank"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me A Coffee" style="height: 60px !important;width: 217px !important;" ></a>

<!-- #endif -->

<!-- #embed-changelog -->
