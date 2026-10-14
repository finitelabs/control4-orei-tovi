# Hardware Validation Checklist

The driver was built from the OREI ToVi API reference (X4UH-CB firmware
1.10.03). An X4UH-CB on that firmware, with X4UH-KVM-ETX encoders and
X4UH-KVM-ERX decoders on endpoint firmware 1.10.01, has since been probed over
Telnet byte by byte. Both emulators (`test/tovi_fixtures.lua` in the unit tests
and `test/emulator/tovi_emulator.py` for a live Control4 controller) now do by
default what it did, and `test/fixtures/hardware` holds the blocks it printed
and, read by read, what it sent a Telnet client at its normal prompt.

These are the behaviors the reference leaves open, in the order they matter.
Each item names what to do on a real system and what the driver assumes. The
last column says what the controller did: **Verified** where it did what the
driver assumes, **Differs** where it did something else, and **Not checked**
where it was not asked. The probe was a Telnet client: it shows what the
controller does, not the driver doing its part, so every row is still worth
running once with the driver.

Before starting, set **Log Level** to `6 - Ultra` and **Log Mode** to `Print`:
the Lua output then shows every command the driver sends and every reply. The
**Send Raw Command** programming command and the **Print Endpoint Report**
action cover most of the checks.

## 1. Connection

| Check | How | Driver assumes | On FW 1.10.03 |
| --- | --- | --- | --- |
| Connect and prompt | Set the IP address. `Driver Status` reaches `Connected`. | The driver sends no command until what the controller prints on connect has arrived (300 ms of quiet, 2 s at most; Telnet option requests are refused as they arrive). It then sends a bare CR and waits for a prompt `X4UH-CB>` with nothing in front of it, then for the line to stay quiet for 300 ms plus however long that prompt took. A greeting whose prompt arrives only after that CR has gone out is still read as the greeting, not as the CR's answer. The Ultra log shows each step as `sync ->` and `sync <-`, and everything received, prompt or not, as `sync <~`. | **Verified.** On connect the controller sends four Telnet option requests (`WILL SGA`, `WILL ECHO`, `DONT ECHO`, `DO BINARY`), then CR LF, a rule of 64 `=`, `Welcome To X4UH-CB Terminal Control System`, `FW Version: 1.10.03`, `Type "HELP" For More Information`, a rule, and `X4UH-CB> `. It arrived 75 to 340 ms after the connection opened, the slowest behind the output of a command another connection had sent, which a new connection receives too. The controller prints the same greeting while its command line is in guest mode. |
| Bare CR | Info log of a connect. | A bare CR earns a prompt. If none comes within about 5 s but something does, the CR's own echo included, the driver sends `TOV GET STATUS`, waits up to 20 s for the status block, then for the line to stay quiet for 5 s plus however long the block took, and takes that as proof of a working command line instead. The log then says `did not answer a carriage return in time`, and every connect, and every resync after a command times out, takes at least 10 s longer. Record that line if it appears. A CR that draws nothing at all on a connection that was greeted is taken for guest mode: see `Left in guest mode`. | **Verified.** A bare CR is answered CR LF and `X4UH-CB> ` in 25 to 105 ms. A CR LF runs a command once: the LF is ignored. |
| `EXITGUEST` on connect | Info log of a connect. | It is not sent to a command line that answers its CR, or that sends anything at all in the 5 s after it, and never on a connection the driver has been connected on. If a connection still closes before `Connected`, or the driver gives up on it, the log says how long it lasted and what the controller had sent. Record it, and whether `EXITGUEST` is in the Ultra log. | **Verified.** At a normal prompt `EXITGUEST`, with or without text after it, is echoed and answered with an empty line and a prompt, and the controller closes that connection within milliseconds of printing them. There is no verdict: the API reference's `[SUCCESS]Exit guest.` is not what it prints there. What it does to other connections is **not checked**: each time, the probe had only that one open. |
| Left in guest mode | With the driver's IP address cleared, type `TOV SET DEC ddd GUEST` in a Telnet session and close it. Set the IP address again. | The command line is still in guest mode and executes nothing: it greets the connection and then sends nothing at all, not even the echo of a CR. When the driver's bare CR has drawn nothing for about 5 s, the driver sends `EXITGUEST` with no CR behind it, and on the controller's `[SUCCESS]` or `[ERROR]` line, without waiting for a prompt, a bare CR. That line must be the first thing the controller says behind `EXITGUEST`: one that follows another command's echo is another client's reply, which every connection is sent, and is not taken for it. `Driver Status` reaches `Connected` about 6 s after the connection opens, having sent one CR out of the endpoint's RS-232 port, and the log says `was not answering until it was sent EXITGUEST` with the controller's answer. If no verdict comes within a second, the driver sends the CR that ends the line, waits 5 s more for one, and then goes on with the bare CR and `TOV GET STATUS`; the log then says `did not acknowledge` if it connects. If the connection closes within 5 s of `EXITGUEST`, or of the CR that ends its line (that one, or the one sent behind a verdict), the log says `asked to leave guest mode`, the driver reconnects after 2 s, and it does not send `EXITGUEST` again until the controller has answered a command, ten minutes have passed, or the driver's address, port, or control method is changed. For ten minutes after `EXITGUEST` has been sent or a connection has closed on it, and on a connection that was not greeted (the rear RS-232 port), it is sent only when two rounds of bare CR and `TOV GET STATUS`, and then one more CR, have drawn nothing, about 56 s after connecting. The ten minutes end early only where the connection it was sent on answered it alone, within the second, and then answered a command with that command's echo in front, and only where none were already running when it was sent: after a connection has closed on `EXITGUEST`, or after one that went unanswered, nothing a later connection does ends them early, and each `EXITGUEST` sent meanwhile starts them again. Record what happened, how long it took, and the Ultra log. If the status says `The controller is not answering commands`, run `Leaving guest mode` in section 5 before power-cycling the X4UH-CB. | **Verified** with a Telnet client; the driver's own recovery is **not checked**. Guest mode outlived the connection that entered it. A new connection got the greeting and its prompt and then no answer to a CR or to a command. `EXITGUEST`, with no terminator, was answered CR LF, `[SUCCESS]Exit guest.`, CR LF in 25 to 70 ms, with no prompt after it and the connection left open; a CR sent a second later drew CR LF and the prompt. The driver takes the verdict as it arrives, with no prompt after it, and sends that CR itself. If the log says `did not acknowledge`, no verdict line came: record the Ultra log. |
| Guest mode entered while connected | With the driver connected, type `TOV SET DEC ddd GUEST` in a Telnet session and close it. | The driver's commands time out and its bare CR draws nothing. That connection's CR was answered once, so it is not sent `EXITGUEST`, which closes a connection at a normal prompt: after three rounds of bare CR and `TOV GET STATUS`, about a minute and a half, `Driver Status` reads `The controller is not answering commands`, the driver reconnects after 2 s, and it leaves guest mode from the new connection as in `Left in guest mode`. Meanwhile its commands and CRs go out of the endpoint's RS-232 port. Record how long it takes until `Connected`, and the Info log. | **Not checked.** |
| Echo | Ultra log after connect. | Once a connection has echoed a line the driver typed, while one of the driver's commands was in flight, a reply is the output that opens with the echo of the command in flight and runs to the next prompt, and the echo line is dropped. Output that opens with anything else, such as another client's command and its reply or a prompt alone, is passed over: the Info log says `is not the reply to this driver's command` once per connection, and the Debug log each time. Until an echo has been seen, and on a line that echoes nothing, the first output to reach a prompt is the reply. If the reply to a command then arrives after that command was given other output, the Warning log says `arrived after other output had been taken for it` and names the command: record it. | **Verified.** The controller echoes whatever is typed at the prompt, as it arrives and over several reads, to every connection, and goes on doing so after the driver refuses `WILL ECHO`. A CR is echoed as CR LF. A one-line reply reads echo, reply, empty line, prompt; a block reads echo, empty line, block, empty line, prompt (`TOV GET SEARCH STATUS` has no empty line in front of its block). The prompt can trail a block's closing rule by 300 ms. |
| Echo of a long command | Send an IR code of several hundred characters, for example with **Send IR**, and read the Ultra log. | A line of output is taken for the echo of the driver's command in three cases: it is the command; it ends with the command, behind what another client had half typed on the same line (commands of 8 characters or more); or it is shorter than the command, 48 characters or more, and the command starts with all of it, which is an echo cut short or wrapped onto a second line. What that guarantees: a line as long as the command, or longer, is its echo only if it ends with the whole command, so two commands of one length, such as two IR codes for one endpoint, are never taken for each other however much of their start is the same, and neither is a longer command that starts with the driver's. That holds while echoes come back whole; if a controller cuts or wraps the echo of a long command, another client's command that is the same up to the cut reads the same and its reply is taken. What it does not: a shorter command of 48 characters or more that the driver's command starts with, such as the same serial string without its last byte, typed by another client while the driver's is in flight, reads exactly like the driver's echo cut short, and its reply is taken for the driver's. (Where that shorter command is one the driver sent itself and its echo has not come back yet, as after a timeout, its late reply is known for what it is and passed over.) And if the echo of a long command comes back in any other way (cut to fewer than 48 characters, changed, or not at all), long commands time out (`did not answer`) although the controller ran them. Record whether the echo comes back whole, wrapped, or cut, and at which character. | **Not checked.** The echo of a line longer than 56 characters has not been seen on a controller. The longest line seen echoed was 56 characters, and it came back whole. |
| `TOV` prefix | Works if status polls succeed. | Every command starts with `TOV`, as the API reference shows. | **Verified.** Keywords are read in any letter case and IDs need no zero padding. A first word that is no command, `TOV` alone, and `TOV` with an unknown word get `[ERROR]Command not found.` |
| Session survives idle | Leave the system idle for an hour. | No idle timeout, or the driver reconnects with backoff. | **Not checked.** A connection that sent nothing for 45 s stayed open. |
| RS-232 control | `Control Method` = `Serial`, bound to a serial port. | 57600 8N1, as the API reference gives it. If nothing answers, try 115200. | **Not checked.** The status block reads `Baud 57600`. |

## 2. Status parsing

| Check | How | Driver assumes | On FW 1.10.03 |
| --- | --- | --- | --- |
| Endpoint list | **Print Endpoint Report**; compare with OREI's web interface. | `TOV GET STATUS` layout as in the reference, including names with spaces. | **Verified** against the parser, which reads every field of the captured blocks. The layout is the reference's, with these additions: the empty line under the baud row ends in a bare LF; `NET/Sig` reads `On /On ` with a space after it; each LAN row that uses DHCP has a `(static:...)` line under it; and a detail block's `IM` row reads `DHCP` where the reference shows `Static`. `TOV GET DEC 0 STATUS` and `TOV GET ENC 000 STATUS` return every endpoint in one block. |
| Offline endpoint | Unplug a decoder's network cable for two polls. | The row stays listed with `NET Off`; the driver reports it offline after two polls. | **Not checked.** |
| Removed endpoint | Delete an endpoint in OREI's interface, then **Remove Missing Endpoints**. | The row disappears from `GET STATUS`. | **Not checked.** An ID that is not in the system, in range or not, answers `[ERROR]Decoder ddd does not exist.` |
| Large system | Note how long `TOV GET STATUS` takes (Ultra log timestamps). | Under 15 seconds; the poll interval default is 10 seconds. | **Not checked** on a large system. With three encoders and three decoders it took about 330 ms, a detail block 150 to 500 ms, and a one-line reply 55 to 220 ms. |
| No route | A decoder with nothing routed. | `From 000`, shown as source `0`. | **Not checked**: no decoder had nothing routed. `From 000` does not have to mean that, though. One decoder read `From 000` in every status block, and `003` for video, audio and USB in both the `>>Fix` and the `>>Sel` row of every detail block, four times within 200 ms of each other. The driver takes a decoder's video source from `From` and its audio source from `>>Sel`, so it would show that decoder with video source `0` and audio source `3`. Which of the two its display follows is not established: record what such a decoder is showing. |

## 3. Routing

| Check | How | Driver assumes | On FW 1.10.03 |
| --- | --- | --- | --- |
| Room selection | Select a source in a room. | `TOV SET DEC ddd SWITCH eee VIDEO` then `AUDIO` (Audio Follows Video). | **Verified.** `[SUCCESS]Set decoder ddd video from encoder eee.` and `... audio from encoder eee.`; `USB` answers `... USB from encoder eee.`, in capitals. An encoder that is not in the system answers `[ERROR]Encoder eee does not exist.` |
| Disconnect | `Room Off Action` = `Disconnect Source`, turn the room off. | `SWITCH 000 VIDEO` clears the route. | **Not checked** for video and audio. `SWITCH 000 IR`, `CEC` and `RS232` answer `[SUCCESS]Set decoder ddd unlocking IR signals.` and likewise. |
| Output off/on | Default room off, then select a source again. | `OUTPUT OFF`, then `OUTPUT ON` on the next selection. | `OUTPUT OFF` answers `[SUCCESS]Set decoder ddd output off.` and `OUTPUT MUTE OFF` `[SUCCESS]Set decoder ddd output mute off.` `OUTPUT ON` is **not checked**. |
| External change | Change a route in OREI's interface. | Control4 shows it after the next poll. | **Not checked.** |

## 4. IR pass-through

| Check | How | Driver assumes | On FW 1.10.03 |
| --- | --- | --- | --- |
| Pronto codes fire | Bind a TV's IR driver to **Decoder N IR**; send Power and Volume. | `TOV SET DEC ddd IR SEND <Pronto words>` takes the device driver's Pronto pattern as-is. | **Not checked.** |
| Hold | Hold volume up in a navigator. | Re-sending the code every 150 ms ramps volume; the driver stops on release or after 15 s. | **Not checked.** |
| Repeat count | A code with repeat count 2 or more. | Each send is one transmission; if codes register twice, set `Honor IR Repeat Count` to `No`. | **Not checked.** |
| Long codes | A code over 390 words. | Skipped with a warning in the Lua output (1998-character command limit). | **Not checked.** |

## 5. RS-232 pass-through

| Check | How | Driver assumes | On FW 1.10.03 |
| --- | --- | --- | --- |
| Settings | Bind a serial device driver to **Decoder N RS-232**. | `GUEST ON BR n BIT 8n1` applies the device driver's baud and format. | **Verified.** `GUEST ON BR 5 BIT 8n1` answers `[SUCCESS]Set serial guest mode config done.`, and the detail block's `SGEn/Br/Bit` column then reads `On  /5 /8n1` (an untouched port reads `Off /9 /8n1`). A decoder whose port is set `GUEST ON` refuses an RS-232 route from an encoder, `[ERROR]Decoder ddd can not change source in guest mode.`, which the driver logs when `RS-232 Follows Video` is on; `SWITCH 000 RS232` is still accepted. |
| Send | Send a command from the device driver. | Director hands the driver each write as base64, and `SENDGUEST HEX` puts the decoded bytes out unchanged, with no CR/LF added. Check that the device receives exactly what the device driver sent. | `SENDGUEST HEX` answers `[SUCCESS]Set decoder ddd serial guest message success.` and nothing else: nothing the device sends back appears on the command line. That the device received exactly what was sent is **not checked**. |
| Send to an offline endpoint | Unplug a decoder's network cable, wait two polls, send a serial command to it. | `SENDGUEST HEX` returns an `[ERROR]` promptly and the next command proceeds. Record the reply and how long it took. | **Not checked.** |

### One command line, and guest mode

The driver keeps one connection to the controller and never enters guest mode,
so RS-232 pass-through is send-only. The controller has one command line that
every Telnet client shares: every connection receives the echo and the output of
every other connection's commands, guest mode belongs to the command line and
not to the session that asked for it, and it outlives that session. The API
reference does not say so. Input is not shared: each connection types its own
line, and the lines run one after another. The checks below were made with a
Telnet client and are what returning replies to serial device drivers would
have to be built on; the ones still open say so.

Disconnect the driver first and check `Driver Status`: with `Control Method` =
`Network`, clear `IP Address` (it reads `Enter the controller's IP address`);
with `Serial`, unbind the **Controller RS-232** connection (it reads
`Bind the Controller RS-232 connection to a serial port`). A connected driver
polls the same command line. Once its polls go unanswered it gives its
connection up, after about a minute and a half, and the `EXITGUEST` it sends
from the next one ends guest mode in the middle of a check.

Use a Telnet client that logs the session and sends each key as it is typed
(local line editing off). A client that holds a line until Enter sends nothing
for the steps marked "without Enter", and what was typed goes out with the next
command. Open two windows, **A** and **B**, and record exactly what each one
prints. `ddd` is the three-digit ID of an online decoder, for example `003`.
Connect a PC running a serial terminal to that decoder's RS-232 port in place of
the display, to see what leaves the port and to answer by hand.

| Check | How | To record | On FW 1.10.03 |
| --- | --- | --- | --- |
| Shared output | In A send `TOV GET STATUS`. | Does the status block also appear in B? | **Verified.** It does, with the echo of the command in front of it. So does every verdict, `[SUCCESS]Exit guest.` included. |
| Shared input | In A type `TOV GET` without Enter; in B type a space, `STATUS`, and Enter. | Is it executed as one command, and where is it printed? | **Differs** from one shared parser: input is kept per connection. `TOV GET GP` typed in A and `IO 1 LEVEL` and Enter in B ran as two lines. B's got `[ERROR]Command not found.`; A's, finished with Enter afterwards, got `[ERROR]Unknown parameter. Type "HELP" for more reference.` What B typed was echoed to A as well. |
| `EXITGUEST` at a prompt | In A send `EXITGUEST`. | The exact text, and whether A and B are still connected afterwards. | A reads its echo, an empty line and a prompt, and is closed within milliseconds of the prompt. `EXITGUEST BAD` does the same. Whether B is still connected is **not checked**: the probe had only A open each time. |
| Entering guest mode | In A send `TOV SET DEC ddd GUEST`, then type a line in A and answer it from the serial terminal. | Is anything printed on entry? Does the line leave the port as it is typed or on Enter? Does the answer show in A, B, or both? | The command is echoed and nothing else is printed: no verdict and no prompt. Nothing typed afterwards is echoed. What leaves the port, and where an answer shows, is **not checked**: nothing came back for anything sent, in windows of 2.5 to 8 s. |
| Guest mode is global | With A in guest mode, press Enter in B and send `TOV GET STATUS`. | Does anything print in either window, and does the text come out of the port? | **Verified** that nothing prints in either window and that what B sent is not run afterwards. Whether it comes out of the port is **not checked**. |
| Guest mode outlives a session | Close A without `EXITGUEST`; send `TOV GET STATUS` in B; open a third window. | Is B answered? What does the new window print on connect? | **Verified.** The new window prints the greeting and its prompt, and then gets no answer to Enter. |
| Leaving guest mode | In guest mode send `xxEXITGUEST` and Enter. If that left guest mode, enter it again. Type `EXITGUEST` without Enter, wait five seconds, press Enter. If guest mode is still on, paste `EXITGUEST` and Enter as one piece. | Which step left guest mode, and the exact output each time. Does `EXITGUEST` come out of the port? | **Verified.** `abcEXITGUEST` with no Enter left it, and so did `exitguest`, and `EXIT` followed half a second later by `GUEST`. Each time every connection read CR LF, `[SUCCESS]Exit guest.`, CR LF, with no prompt until the next Enter. `EXITGUEST` and Enter in one piece, and what comes out of the port, are **not checked**. The driver sends `EXITGUEST` with no Enter, the form that left guest mode here, and the Enter a second later only if no verdict has come by then. |
| Guest mode ending by itself | Enter guest mode and leave it idle for five minutes; then power-cycle the decoder. | Does either end guest mode, and is anything printed? | **Not checked.** |
| Refusals | Send `TOV SET DEC 099 GUEST` (an ID that is not in the system), and `TOV SET DEC ddd GUEST` with that decoder unplugged. | The text, and the seconds until it appears. | An ID that is not in the system: `[ERROR]Decoder 999 does not exist.` A port that is not set `GUEST ON`: `[ERROR]Enable encoder 001 serial guest mode first by "SET ENC [enc] GUEST ON BR [br] BIT [bit]".` A decoder whose port was set `GUEST ON` and still could not be entered: `[ERROR]Connect to decoder 002 guest port 6752 failed.` Each came with a prompt within 90 ms and left the command line at its prompt. An unplugged decoder is **not checked**. |

Several of these checks leave the command line in guest mode. Before
`Refusals`, and when you finish, send `EXITGUEST` in the form that worked in
`Leaving guest mode` and confirm that `TOV GET STATUS` prints the status block.
If no form leaves guest mode, record that and power-cycle the X4UH-CB before
setting the driver's IP address again.

## 6. Other commands

| Check | How | Driver assumes | On FW 1.10.03 |
| --- | --- | --- | --- |
| Display Power | **Display Power** On/Off on a CEC display. | CEC frames `40 04` (Image View On) and `40 36` (Standby) from the decoder; the endpoint does not add its own header byte. | **Not checked.** |
| Reboot Endpoint | Reboot a decoder. | It drops offline and returns within three minutes without firing outage events. | **Not checked.** |
| Identify | **Identify Endpoint**. | `LED ON 90` flashes the LED. | **Not checked.** |
| Copy EDID | **Copy EDID** from a decoder to an encoder. | `TOV SET ENC eee EDID COPY ddd`. | **Not checked.** |

## 7. Where the controller differs from the API reference

Seen on firmware 1.10.03, beyond what the tables above say:

- A word `TOV GET` does not know answers
  `[ERROR]Unknown parameter. Type "HELP" for more reference.`, not the
  reference's `[ERROR]GET unknow param.` A bad keyword or a non-numeric ID after
  `SET` or `GET DEC` answers `[ERROR]DEC unknow param. Type "HELP" for more reference.`
- `TOV GET GPIO 1 LEVEL` answers `[SUCCESS]Get GPIO 01 real input level 1.`, and
  `TOV GET GPIO 1 STATUS`, `TOV GET SEARCH STATUS` and `TOV GET WALL 01 STATUS`
  print blocks. The search block lists endpoints in an order of its own, not by
  ID, and the line under its title ends in a bare LF.
- `HELP` and `?` print the whole command list as one block of about 17 KB.
- The prompt after `TOV GET ENC 000 STATUS` had not arrived a second after the
  block's closing rule, and came in front of the echo of the next command.

Record anything that differs, with the Ultra log lines, in a GitHub issue.
