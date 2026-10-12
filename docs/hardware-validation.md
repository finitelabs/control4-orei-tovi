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
| Connect and prompt | Set the IP address. `Driver Status` reaches `Connected`. | The driver sends no command until what the controller prints on connect has arrived (300 ms of quiet, 2 s at most; Telnet option requests are refused as they arrive). It then sends a bare CR and waits for a prompt `X4UH-CB>` with nothing in front of it, then for the line to stay quiet for 300 ms plus however long that prompt took. The Ultra log shows each step as `sync ->` and `sync <-`, and everything received, prompt or not, as `sync <~`. Record what the controller prints on connect. |
| Bare CR | Info log of a connect. | A bare CR earns a prompt. If none comes within about 5 s the driver sends `TOV GET STATUS`, waits up to 20 s for the status block, then for the line to stay quiet for 5 s plus however long the block took, and takes that as proof of a working command line instead. The log then says `did not answer a carriage return in time`, and every connect, and every resync after a command times out, takes at least 10 s longer. Record that line if it appears. |
| `EXITGUEST` on connect | Info log of a connect. | It is not sent. An X4UH-CB closed the connection of a driver build that opened every connection with `EXITGUEST` (`Connection closed by the controller` within a second, on every attempt), though the API reference shows `[SUCCESS]Exit guest.` at a normal prompt. If a connection still closes before `Connected`, or the driver gives up on it, the log says how long it lasted and what the controller had sent. Record it. |
| Left in guest mode | With the driver's IP address cleared, type `TOV SET DEC ddd GUEST` in a Telnet session and close it. Set the IP address again. | The command line is still in guest mode and executes nothing. When two rounds of bare CR and `TOV GET STATUS`, and then one more CR, have drawn nothing, about 56 s after connecting, the driver sends `EXITGUEST` + CR once and waits 5 s for the controller's `[SUCCESS]` or `[ERROR]`, then sends the bare CR again. `Driver Status` reaches `Connected` and the log says `was not answering until it was sent EXITGUEST`, with the controller's answer or `did not acknowledge`. If the connection closes within 5 s of `EXITGUEST` instead, the log says `asked to leave guest mode`, the driver reconnects at once, and it does not send `EXITGUEST` again until the controller has answered a command, ten minutes have passed, or the driver's address, port, or control method is changed. Record either, and the Ultra log. If the status says `The controller is not answering commands`, run `Leaving guest mode` in section 5 before power-cycling the X4UH-CB. |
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
| Send | Send a command from the device driver. | Director hands the driver each write as base64, and `SENDGUEST HEX` puts the decoded bytes out unchanged, with no CR/LF added. Check that the device receives exactly what the device driver sent. |
| Send to an offline endpoint | Unplug a decoder's network cable, wait two polls, send a serial command to it. | `SENDGUEST HEX` returns an `[ERROR]` promptly and the next command proceeds. Record the reply and how long it took. |

### One command line, and guest mode

The driver keeps one connection to the controller and never enters guest mode,
so RS-232 pass-through is send-only. A log from a real X4UH-CB is explained line
for line by the controller having one command line that every Telnet client
shares: input from all of them feeds one parser, guest mode belongs to the
command line and not to the session that asked for it, and it outlives that
session. The API reference does not say so. These checks settle it, and are
what returning replies to serial device drivers would have to be built on.

Disconnect the driver first and check `Driver Status`: with `Control Method` =
`Network`, clear `IP Address` (it reads `Enter the controller's IP address`);
with `Serial`, unbind the **Controller RS-232** connection (it reads
`Bind the Controller RS-232 connection to a serial port`). A connected driver
polls the same command line, and the `EXITGUEST` it sends once its polls go
unanswered ends guest mode in the middle of a check.

Use a Telnet client that logs the session and sends each key as it is typed
(local line editing off). A client that holds a line until Enter sends nothing
for the steps marked "without Enter", and what was typed goes out with the next
command. Open two windows, **A** and **B**, and record exactly what each one
prints. `ddd` is the three-digit ID of an online decoder, for example `003`.
Connect a PC running a serial terminal to that decoder's RS-232 port in place of
the display, to see what leaves the port and to answer by hand.

| Check | How | To record |
| --- | --- | --- |
| Shared output | In A send `TOV GET STATUS`. | Does the status block also appear in B? |
| Shared input | In A type `TOV GET` without Enter; in B type a space, `STATUS`, and Enter. | Is it executed as one command, and where is it printed? |
| `EXITGUEST` at a prompt | In A send `EXITGUEST`. | The exact text, and whether A and B are still connected afterwards. |
| Entering guest mode | In A send `TOV SET DEC ddd GUEST`, then type a line in A and answer it from the serial terminal. | Is anything printed on entry? Does the line leave the port as it is typed or on Enter? Does the answer show in A, B, or both? |
| Guest mode is global | With A in guest mode, press Enter in B and send `TOV GET STATUS`. | Does anything print in either window, and does the text come out of the port? |
| Guest mode outlives a session | Close A without `EXITGUEST`; send `TOV GET STATUS` in B; open a third window. | Is B answered? What does the new window print on connect? |
| Leaving guest mode | In guest mode send `xxEXITGUEST` and Enter. If that left guest mode, enter it again. Type `EXITGUEST` without Enter, wait five seconds, press Enter. If guest mode is still on, paste `EXITGUEST` and Enter as one piece. | Which step left guest mode, and the exact output each time. Does `EXITGUEST` come out of the port? |
| Guest mode ending by itself | Enter guest mode and leave it idle for five minutes; then power-cycle the decoder. | Does either end guest mode, and is anything printed? |
| Refusals | Send `TOV SET DEC 099 GUEST` (an ID that is not in the system), and `TOV SET DEC ddd GUEST` with that decoder unplugged. | The text, and the seconds until it appears. |

Several of these checks leave the command line in guest mode. Before
`Refusals`, and when you finish, send `EXITGUEST` in the form that worked in
`Leaving guest mode` and confirm that `TOV GET STATUS` prints the status block.
If no form leaves guest mode, record that and power-cycle the X4UH-CB before
setting the driver's IP address again.

## 6. Other commands

| Check | How | Driver assumes |
| --- | --- | --- |
| Display Power | **Display Power** On/Off on a CEC display. | CEC frames `40 04` (Image View On) and `40 36` (Standby) from the decoder; the endpoint does not add its own header byte. |
| Reboot Endpoint | Reboot a decoder. | It drops offline and returns within three minutes without firing outage events. |
| Identify | **Identify Endpoint**. | `LED ON 90` flashes the LED. |
| Copy EDID | **Copy EDID** from a decoder to an encoder. | `TOV SET ENC eee EDID COPY ddd`. |

Record anything that differs, with the Ultra log lines, in a GitHub issue.
