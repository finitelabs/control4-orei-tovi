# Hardware Validation Checklist

The driver was built from the OREI ToVi API reference (X4UH-CB firmware
1.10.03) and tested against an emulator of that command set, in unit tests and
on a live Control4 controller. These are the behaviors the reference leaves
open, in the order they matter. Each item names what to do on a real system and
what the driver assumes.

Before starting, set **Log Level** to `6 - Ultra` and **Log Mode** to `Print`:
the Lua output then shows every command the driver sends and every reply. The
**Send Raw Command** programming command and the **Print Endpoint Report**
action cover most of the checks.

## 1. Connection

| Check | How | Driver assumes |
| --- | --- | --- |
| Connect and prompt | Set the IP address. `Driver Status` reaches `Connected`. | A banner, then a prompt `X4UH-CB>` with no newline; a bare CR returns a prompt. Prompts may arrive back to back on one line. |
| Echo | Ultra log after connect. | Echoed command lines are dropped if the controller echoes. |
| `TOV` prefix | Works if status polls succeed. | Every command starts with `TOV`, as the API reference shows. |
| Session survives idle | Leave the system idle for an hour. | No idle timeout, or the driver reconnects with backoff. |
| RS-232 control | `Control Method` = `Serial`, bound to a serial port. | 57600 8N1, as the API reference gives it. If nothing answers, try 115200. |

## 2. Status parsing

| Check | How | Driver assumes |
| --- | --- | --- |
| Endpoint list | **Print Endpoint Report**; compare with OREI's web interface. | `TOV GET STATUS` layout as in the reference, including names with spaces. |
| Offline endpoint | Unplug a decoder's network cable for two polls. | The row stays listed with `NET Off`; the driver reports it offline after two polls. |
| Removed endpoint | Delete an endpoint in OREI's interface, then **Remove Missing Endpoints**. | The row disappears from `GET STATUS`. |
| Large system | Note how long `TOV GET STATUS` takes (Ultra log timestamps). | Under 15 seconds; the poll interval default is 10 seconds. |
| No route | A decoder with nothing routed. | `From 000`, shown as source `0`. |

## 3. Routing

| Check | How | Driver assumes |
| --- | --- | --- |
| Room selection | Select a source in a room. | `TOV SET DEC ddd SWITCH eee VIDEO` then `AUDIO` (Audio Follows Video). |
| Disconnect | `Room Off Action` = `Disconnect Source`, turn the room off. | `SWITCH 000 VIDEO` clears the route. |
| Output off/on | Default room off, then select a source again. | `OUTPUT OFF`, then `OUTPUT ON` on the next selection. |
| External change | Change a route in OREI's interface. | Control4 shows it after the next poll. |

## 4. IR pass-through

| Check | How | Driver assumes |
| --- | --- | --- |
| Pronto codes fire | Bind a TV's IR driver to **Decoder N IR**; send Power and Volume. | `TOV SET DEC ddd IR SEND <Pronto words>` takes the device driver's Pronto pattern as-is. |
| Hold | Hold volume up in a navigator. | Re-sending the code every 150 ms ramps volume; the driver stops on release or after 15 s. |
| Repeat count | A code with repeat count 2 or more. | Each send is one transmission; if codes register twice, set `Honor IR Repeat Count` to `No`. |
| Long codes | A code over 390 words. | Skipped with a warning in the Lua output (1998-character command limit). |

## 5. RS-232 pass-through

| Check | How | Driver assumes |
| --- | --- | --- |
| Settings | Bind a serial device driver to **Decoder N RS-232**. | `GUEST ON BR n BIT 8n1` applies the device driver's baud and format. |
| Send Only | Send a command from the device driver. | `SENDGUEST HEX` bytes go out unchanged, with no CR/LF added. |
| Two-Way | `Serial Pass-Through` = `Two-Way`; check the device driver gets replies. | A second Telnet session in `GUEST` mode passes bytes both ways; `EXITGUEST` + CR leaves it. |
| Session limit | Bind several RS-232 connections in Two-Way. | Unknown limit. Note how many sessions the controller accepts. |

## 6. Other commands

| Check | How | Driver assumes |
| --- | --- | --- |
| Display Power | **Display Power** On/Off on a CEC display. | CEC frames `40 04` (Image View On) and `40 36` (Standby) from the decoder; the endpoint does not add its own header byte. |
| Reboot Endpoint | Reboot a decoder. | It drops offline and returns within three minutes without firing outage events. |
| Identify | **Identify Endpoint**. | `LED ON 90` flashes the LED. |
| Copy EDID | **Copy EDID** from a decoder to an encoder. | `TOV SET ENC eee EDID COPY ddd`. |

Record anything that differs, with the Ultra log lines, in a GitHub issue.
