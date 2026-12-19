<p><img src="https://drivercentral.io/images/companies/61/OREI%20ToVi/facts-strip-1200x68.png?1797461281000" alt="" width="1200" height="68" /></p>

## Overview

*This software is neither affiliated with nor endorsed by either Control4 or
OREI.*

Control an OREI ToVi AV-over-IP system from Control4 as a native matrix switch.
The driver talks to the X4UH-CB controller directly, over the local network or a
Control4 RS-232 port, with no cloud service in between. Each encoder is a source
and each decoder an output, so rooms switch sources as they do on any Control4
matrix. Every encoder and decoder also gets IR and RS-232 connections, so
Control4's IR and serial drivers reach the equipment behind it.

## Features

- One driver for the whole system, over the network or RS-232
- Native Control4 matrix switching, with separate video and audio
- Audio, USB, IR, RS-232 and CEC that can follow video
- Room off that turns the decoder's output off, disconnects the source or leaves
  it connected, as you choose
- IR and RS-232 connections for every encoder and decoder, with a serial
  device's replies returned to its driver
- Endpoint health monitoring, with events when an encoder or decoder goes
  offline and when a source's signal or a display comes or goes
- Programming commands for routing, CEC, relays, and routing and video wall
  presets
- Route changes made outside Control4 shown in Control4

## System requirements

- Control4 OS 3.3+
- An OREI ToVi X4UH-CB controller with its encoders and decoders added to it
- A network connection to the X4UH-CB control port with Telnet on, or a Control4
  RS-232 port wired to it
- A network switch for the encoders and decoders with jumbo frames and IGMP
  snooping turned on

## Compatibility

The driver works with the OREI ToVi X4UH models below and comes in sizes from
4x4 to 128x128. It has been tested with controller firmware 1.10.01 and 1.10.03.

| Model        | Type            |
| ------------ | --------------- |
| X4UH-CB      | ToVi controller |
| X4UH-KVM-ETX | ToVi encoder    |
| X4UH-KVM-ERX | ToVi decoder    |

The X4UH-UC-ETX encoder has not been tried with the driver yet.
