-- A ToVi controller (X4UH-CB) emulator for driver tests, plus a fake Control4 TCP
-- client wired to it.
--
-- By default the emulator does what an X4UH-CB on firmware 1.10.03 does, byte
-- for byte, and test/fixtures/hardware holds the blocks it is pinned to:
--   * It greets a new connection with four Telnet option requests, five lines
--     and a prompt. The greeting is what a controller prints, not a guess.
--   * It echoes whatever is typed at the prompt, as it is typed, to every
--     client, and a CR as CR LF. So a bare CR answers CR LF and the prompt, a
--     one-line reply reads echo, reply, empty line, prompt, and a block reads
--     echo, empty line, block, empty line, prompt. TOV GET SEARCH STATUS has no
--     empty line in front of its block, and two blocks hold a line that ends in
--     a bare LF. A LF that is typed is ignored.
--   * Its errors and successes are worded as the controller words them.
--   * EXITGUEST at a normal prompt, with or without text after it, prints an
--     empty line and a prompt and then closes that client's connection.
--   * TOV SET DEC|ENC n GUEST and SENDGUEST are refused until the port has been
--     set GUEST ON, SENDGUEST also over 200 characters of message, and a decoder whose port is set GUEST ON refuses an RS-232 route from any
--     encoder but 000. An endpoint made with `guestPortDown = true` refuses it
--     as a controller did for a decoder whose guest port it could not connect to,
--     and so does any endpoint for a second after GUEST ON or OFF, while it
--     restarts its guest listener, as endpoints on firmware 1.10.01 did.
-- It keeps routing, health and the settings the status blocks print, so what
-- the driver sets shows up in the next status query. A decoder has a whole route (`source = n`), which the
-- From column of TOV GET STATUS shows, a pin per signal (`fixed`, its >>Fix row),
-- and the source in effect per signal (`routes`, its >>Sel row): the signal's
-- pin, or the whole route where it has none. `SWITCH eee <signal>` pins a signal,
-- `SWITCH 000 <signal>` unpins it, and `SWITCH eee ALL` sets the whole route and
-- leaves pins alone. A decoder can be made with a >>Sel row outside that rule: a
-- controller showed one whose IR, RS-232 and CEC were unpinned and 000 under a
-- whole route of 002.
--
-- It has ONE command line however many clients connect. Every client sees all
-- of its output. Its input is read per client: a line one client has half typed
-- is not joined to what another types. Guest mode belongs to the command line,
-- not to the client that asked for it. Entering it prints only the echo. While
-- it lasts nothing is echoed, whatever any client sends goes out of the
-- endpoint's RS-232 port, and a new connection is greeted like any other.
-- Closing a connection does not end it; only EXITGUEST does: found anywhere in
-- what one client sends, in any letter case, across separate writes and with no
-- terminator, it is answered CR LF, [SUCCESS]Exit guest., CR LF with NO prompt,
-- to every client, and the connection stays open.
--
-- An endpoint made with `device` has something on its RS-232 port that answers
-- what leaves it, `deviceDelayMs` (20 ms) later: "echo" sends the bytes back, as
-- a port with TX wired to RX would, and a function of the bytes returns its
-- answer, or nil for none. `emu:fromPort(kind, id, bytes)` sends bytes from a
-- port at any time. They reach a client only in guest mode for that port, every
-- client in the command line's and only that client in its own, as they are,
-- 0xFF undoubled; anywhere else they are dropped, as nothing a device sent back
-- after SENDGUEST, or at a normal prompt, appeared on a controller.
-- `portReplies` records each, and whether a client heard it.
--
-- What the vendor's API reference describes and the controller does differently
-- is an option:
--   * `banner = "prompt"` sends the prompt alone on connect and `banner = false`
--     nothing at all.
--   * `echo = false` echoes nothing. `echo = "fragments"` delivers the echo in
--     pieces, each a read of its own, as a controller's arrives.
--   * `exitAtPrompt = "success"` answers EXITGUEST at a normal prompt with the
--     reference's [SUCCESS]Exit guest. and keeps the connection, "error" with
--     the [ERROR] any unknown word gets, and "silent" with a prompt alone.
--   * `promptAfterExit = true` prints an empty line and a prompt after the
--     verdict on EXITGUEST in guest mode.
--   * `guestScope = "session"` gives guest mode to the client that asked for it:
--     only that client's input goes to the port, the other clients keep the
--     command line, and guest mode also ends when that client disconnects.
--   * `wording = "reference"` words the replies the reference words differently
--     as it does: [ERROR]GET unknow param. for a word TOV GET does not know, and
--     usb in small letters.
--   * `blankBeforePrompt = false` prints the prompt straight after a one-line
--     reply, as the one session the reference shows as captured has it.
--
-- The other options are for what other firmware might do, and for timing: where
-- guest mode looks for EXITGUEST (`exitMatch`), what EXITGUEST gets in guest
-- mode (`exitInGuest`), whether a bare CR earns a prompt (`answerBlank`) and
-- what else is printed in front of it (`blankPrefix`), whether the command line
-- executes anything at all (`executes`), firmware older than 1.10.03 that does
-- not know SENDGUEST (`sendGuest = "reject"`), how long the greeting takes to
-- come (`bannerDelayMs`; 75 to 340 ms was seen), how long an answer takes
-- (`answerDelayMs`, `statusDelayMs`, and `longIrDelayMs` for an IR code of more
-- than 16 burst pairs: 3 s by default), how long the prompt trails the block it follows (`promptDelayMs`; 300 ms
-- was seen), whether a rebooted endpoint drops offline and returns by itself
-- (`rebootMs`; `Fixtures.REBOOT_MS` is when a decoder on firmware 1.10.01 did),
-- when an encoder's source drops its signal to read an EDID that was copied to it
-- and has it back (`edidSignalMs`, or `false` for one that keeps it;
-- `Fixtures.EDID_SIGNAL_MS` by default), and how long a controller whose network
-- was down lists every endpoint offline once it is back (`networkReturnMs`, started
-- by `emu:networkReturned()`; `Fixtures.NETWORK_RETURN_MS` by default, as firmware
-- 1.10.01 did). Output is never reordered: what takes longer holds back what was
-- asked after it.
--
-- `firmware` is what TOV GET STATUS gives as the controller's firmware, and the
-- greeting and the other blocks print its version. Firmware 1.10.01 ("1.10.01(L)")
-- does not know SENDGUEST unless `sendGuest` says otherwise. Two hundred commands
-- sent to one X4UH-CB on 1.10.01 and then on 1.10.03 were answered alike but for
-- that one: routes, video-wall mode and presets with no wall (a decoder joins one
-- with `wall = n`), EDID copies, default EDID 00 and the code they leave in the
-- EDID column, resolutions and their range, audio inputs, LED, relay, IO, guest
-- settings, IR codes, GPIO, `TOV GET` and `TOV SET` alone, tabs between words, and
-- a line cut at 1999 bytes. A decoder in a wall follows the source of the wall's
-- preset and refuses every route, and its Mode column reads VW and the wall's
-- number. An offline endpoint keeps its last signal or display in
-- the status blocks. A new resolution shows in the status blocks a second after it is set.
-- Words after a complete SWITCH, OUTPUT, MODE, LED ON or AUDIO INPUT are ignored;
-- no other SET command was sent with any, and those are refused here.
--
-- test/emulator/tovi_emulator.py serves the same command line over real Telnet
-- for testing against a live Control4 controller. Its flags are options here:
-- --exit-succeeds is `exitAtPrompt = "success"`, --prompt-after-exit
-- `promptAfterExit = true`, --no-echo `echo = false`, --echo-fragments
-- `echo = "fragments"`, --reference-wording `wording = "reference"`,
-- --no-cr-prompt `answerBlank = false`, --no-blank-line
-- `blankBeforePrompt = false`, --no-sendguest `sendGuest = "reject"`, --long-ir-delay 3
-- `longIrDelayMs = 3000`, --network-return 10 `networkReturnMs = 10000`,
-- --firmware 1.10.01 `firmware = "1.10.01(L)"`,
-- --guest-per-session `guestScope = "session"`, and --banner welcome|prompt|none
-- `banner = true | "prompt" | false`. Every other option is at its default there,
-- except that a rebooted endpoint drops offline and returns there as with
-- `rebootMs = Fixtures.REBOOT_MS`.
-- Four endpoint settings are typed on its stdin while it runs: `route dec 2 enc 3`
-- is `emu:switch(2, 3, "ALL")`, `guestport dec 2 off` is `guestPortDown = true`,
-- `wall dec 2 1` is `wall = 1`, and `device dec 2 echo` is `device = "echo"`
-- (--device-echo sets it on every port). `serial dec 2 ...` there is
-- `emu:fromPort("DEC", 2, ...)`, `network off` drops every client and refuses new
-- ones, as `net.refuse = true` and `client:drop()` do here, and `network on` is
-- `net.refuse = false` and `emu:networkReturned()`.

local Local = require("c4_local")

local Fixtures = {}

local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "."

--- The command list a controller prints for HELP, as one block.
Fixtures.HELP_FILE = HERE .. "/fixtures/hardware/help.txt"

local PROMPT = "X4UH-CB> "
local RULE = string.rep("=", 64)
--- IAC WILL SGA, IAC WILL ECHO, IAC DONT ECHO, IAC DO BINARY.
local TELNET_OPTIONS = "\255\251\3\255\251\1\255\254\1\255\253\0"
--- The greeting a controller on a firmware version sends, the prompt last.
local function greetingFor(version)
  return table.concat({
    "",
    RULE,
    "Welcome To X4UH-CB Terminal Control System",
    "FW Version: " .. version,
    'Type "HELP" For More Information',
    RULE,
    PROMPT,
  }, "\r\n")
end
--- The longest line the command line takes; what is typed beyond it is dropped.
local MAX_LINE = 1999
--- The longest IR SEND line, CR aside, that a controller took.
local MAX_IR_LINE = 1984
--- How long one took to refuse a longer one.
local IR_REFUSAL_MS = 500
--- How long one took over an IR code of more than 16 burst pairs.
local LONG_IR_MS = 3000
--- The longest SENDGUEST message, in characters: for HEX, those of its digits and spaces.
local MAX_SENDGUEST = 200
local SIGNAL_FIELDS = { VIDEO = "video", AUDIO = "audio", IR = "ir", RS232 = "serial", USB = "usb", CEC = "cec" }
-- Each signal's word in a controller's routing replies, and the reference's.
local SIGNAL_WORDS = { VIDEO = "video", AUDIO = "audio", IR = "IR", RS232 = "RS232", USB = "USB", CEC = "CEC" }
local REFERENCE_WORDS = { VIDEO = "video", AUDIO = "audio", IR = "ir", RS232 = "serial", USB = "usb", CEC = "cec" }
--- The reply to HELP when the command list is not there to print.
local HELP = table.concat({
  "/*Help And Status Commands*/",
  "?/HELP: Print help information.",
  "TOV GET STATUS: Get all status.",
}, "\r\n")
--- The refusal of guest mode, and of SENDGUEST, for a port that is not set GUEST ON.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @param words string How it orders the words of the command it names.
--- @return string reply
local function enableFirst(kind, id, words)
  return string.format(
    '[ERROR]Enable %s %03d serial guest mode first by "SET %s [%s] %s BR [br] BIT [bit]".',
    kind == "ENC" and "encoder" or "decoder",
    id,
    kind,
    kind:lower(),
    words
  )
end
local RESET_SCOPES = {
  ["TOV SET RESET"] = "system",
  ["TOV SET RESET NETWORK"] = "network config",
  ["TOV SET RESET ALL"] = "system and network",
}
local GET_OBJECTS = { STATUS = true, ENC = true, DEC = true, WALL = true, SEARCH = true, GPIO = true }
--- How much of a typed line each of the first reads of its echo carries.
local ECHO_FRAGMENTS = { 6, 1, 3 }

-- A controller named Bypass, 01 and 13 so; the others follow
-- their pattern. "Show" and "close" are a guess from the reference's keywords.
local RESOLUTIONS = {
  "Bypass",
  "1080p@50Hz",
  "1080p@60Hz",
  "720p@50Hz",
  "720p@60Hz",
  "2160p@24Hz",
  "2160p@30Hz",
  "2160p@50Hz",
  "2160p@60Hz",
  "1280x1024@60Hz",
  "1360x768@60Hz",
  "1440x900@60Hz",
  "1680x1050@60Hz",
  "1920x1200@60Hz",
}
local AUDIO_INPUTS = { HDMI = "hdmi", ANA = "analog" }
local GPIO_LEVELS = { LOW = 0, HIGH = 1 }
local GPIO_DIRECTIONS = { IN = "In", OUT = "Out" }

--- When a decoder on firmware 1.10.01 went offline after REBOOT, and when it was
--- back, in ms from the command.
Fixtures.REBOOT_MS = { offline = 12000, online = 44000 }

--- How long a controller whose network came back lists every endpoint offline. One
--- on firmware 1.10.01 still did 5 s after it answered again, and no longer at 15 s.
Fixtures.NETWORK_RETURN_MS = 10000

--- When the source of an encoder on firmware 1.10.01 drops its signal after EDID
--- COPY, and when it is back, in ms from the command. One still had it at 3 s, had
--- dropped it at 6.5 s, and had it again at 16 s.
Fixtures.EDID_SIGNAL_MS = { off = 5000, on = 11000 }

--- Pads every IPv4 octet to three digits, as the controller prints them.
local function padIp(ip)
  return (ip:gsub("%d+", function(octet)
    return string.format("%03d", tonumber(octet))
  end))
end

local function onOff(value)
  return value and "On" or "Off"
end

--- The error for a word a command family does not know.
local function unknown(family)
  return string.format('[ERROR]%s unknow param. Type "HELP" for more reference.', family)
end

--- The SGEn/Br/Bit column of a detail block.
local function guestColumn(endpoint)
  local guest = endpoint.guest
  return string.format("%-4s/%d /%s", onOff(guest.enabled), guest.baudIndex, guest.bits)
end

--- The keys of a table of endpoints, in order.
local function sortedIds(endpoints)
  local ids = {}
  for id in pairs(endpoints) do
    ids[#ids + 1] = id
  end
  table.sort(ids)
  return ids
end

--- The command list a controller prints for HELP, or nil when the file is not there.
local function readHelp()
  local file = io.open(Fixtures.HELP_FILE, "rb")
  if not file then
    return nil
  end
  local text = file:read("*a")
  file:close()
  return text
end

--------------------------------------------------------------------------------
-- Emulator
--------------------------------------------------------------------------------

local Emulator = {}
Emulator.__index = Emulator

--- Creates an emulator.
--- @param opts table|nil { encoders = { [id] = {...} }, decoders = { [id] = {...} },
---   lan = {...}, macs = {...}, hostname = string, searchOrder = {...}, help = string | false,
---   banner = true | "prompt" | false, bannerDelayMs = integer, echo = true | false | "fragments",
---   blankBeforePrompt = bool, wording = "hardware" | "reference",
---   firmware = string, sendGuest = "accept" | "reject", guestScope = "line" | "session",
---   exitMatch = "anywhere" | "write" | "line" | "never",
---   exitAtPrompt = "close" | "success" | "error" | "silent", exitInGuest = "success" | "close" | "refuse",
---   promptAfterExit = bool, answerBlank = bool, blankPrefix = string, executes = bool,
---   answerDelayMs = integer, statusDelayMs = integer, longIrDelayMs = integer, promptDelayMs = integer,
---   deviceDelayMs = integer, rebootMs = { offline = integer, online = integer },
---   networkReturnMs = integer, edidSignalMs = { off = integer, on = integer } | false }
---   Each encoder and decoder can also take `device = "echo" | fun(bytes): string|nil`, and
---   a decoder `wall = n` for the video wall it is assigned to.
function Fixtures.emulator(opts)
  opts = opts or {}
  local emu = setmetatable({}, Emulator)
  -- What a new connection is sent: the controller's greeting, the prompt alone
  -- ("prompt"), or nothing (false).
  emu.banner = opts.banner == nil or opts.banner
  emu.bannerDelayMs = opts.bannerDelayMs or 0
  -- Whether what is typed at the prompt is echoed: in one piece, not at all
  -- (false), or in pieces that each arrive alone ("fragments").
  emu.echo = opts.echo == nil or opts.echo
  -- What TOV GET STATUS gives as the controller's firmware; the greeting and the
  -- other blocks print its version.
  emu.firmware = opts.firmware or "1.10.03(L)"
  emu.encoders = {}
  emu.decoders = {}
  emu.log = {}
  emu.irSends = {}
  emu.serialSends = {}
  emu.portReplies = {}
  emu.cecSends = {}
  -- How long a device on a port takes to answer.
  emu.deviceDelayMs = opts.deviceDelayMs or 20
  -- The clients in guest mode of their own, with `guestScope = "session"`.
  emu.guestClients = {}
  emu.unresponsive = false
  -- What clients wrote while the network was cut, or nil when it is not.
  emu.held = nil
  -- The one command line: its state, who hears its output, and the output that
  -- is still on its way. `port` is whoever feeds it without a connection.
  emu.console = {}
  emu.port = {}
  emu.listeners = {}
  emu.printing = {}
  -- False for the prompt on the line straight after a one-line reply.
  emu.blankBeforePrompt = opts.blankBeforePrompt ~= false
  -- "reference" for the replies the reference words differently.
  emu.wording = opts.wording or "hardware"
  -- "reject" for firmware that does not know SENDGUEST, as 1.10.01 did not.
  emu.sendGuest = opts.sendGuest or (emu:_on1_10_01() and "reject" or "accept")
  -- Whose guest mode is: the command line's, or the client's that asked for it.
  emu.guestScope = opts.guestScope or "line"
  -- Where guest mode looks for EXITGUEST: anywhere in what a client sends, in
  -- any letter case and across its writes; only at the start of a write; only
  -- as a whole CR-terminated line; or never.
  emu.exitMatch = opts.exitMatch or "anywhere"
  -- What EXITGUEST gets at a normal prompt: an empty line, a prompt and the
  -- sender's connection closed; the reference's [SUCCESS]; the [ERROR] any
  -- unknown word gets; or only a prompt.
  emu.exitAtPrompt = opts.exitAtPrompt or "close"
  -- What EXITGUEST gets in guest mode: guest mode left with [SUCCESS], left with
  -- the sender's connection closed, or not left and the sender's connection
  -- closed ("refuse").
  emu.exitInGuest = opts.exitInGuest or "success"
  -- True for an empty line and a prompt after that [SUCCESS].
  emu.promptAfterExit = opts.promptAfterExit == true
  -- Whether an empty line earns a prompt, and what is printed in front of it
  -- besides the echo.
  emu.answerBlank = opts.answerBlank ~= false
  emu.blankPrefix = opts.blankPrefix or ""
  -- False for a command line that prints a prompt for an empty line and does
  -- nothing with anything else.
  emu.executes = opts.executes ~= false
  emu.answerDelayMs = opts.answerDelayMs or 0
  -- How long TOV GET STATUS takes, when that differs from everything else.
  emu.statusDelayMs = opts.statusDelayMs
  -- How long IR SEND takes for a code of more than 16 burst pairs.
  emu.longIrDelayMs = opts.longIrDelayMs or LONG_IR_MS
  -- How long the prompt trails the block it follows.
  emu.promptDelayMs = opts.promptDelayMs or 0
  -- When a rebooted endpoint goes offline and is back, in ms after REBOOT; nil
  -- for one that stays as a test sets it.
  emu.rebootMs = opts.rebootMs
  -- How long networkReturned() lists every endpoint offline, and when that ends.
  emu.networkReturnMs = opts.networkReturnMs or Fixtures.NETWORK_RETURN_MS
  emu.endpointsBackAt = 0
  -- When a source that reads a new EDID drops its signal and has it back, in ms
  -- after EDID COPY; false for one that keeps it.
  emu.edidSignalMs = opts.edidSignalMs == nil and Fixtures.EDID_SIGNAL_MS or opts.edidSignalMs
  -- False for the short text where the command list would be.
  if opts.help ~= false then
    emu.help = opts.help or readHelp()
  end
  emu.lan = opts.lan
    or {
      { name = "01_POE", dhcp = false, ip = "169.254.8.100", gateway = "169.254.8.1", mask = "255.255.0.0" },
      {
        name = "02_CTRL",
        dhcp = true,
        ip = "192.168.6.100",
        gateway = "192.168.6.1",
        mask = "255.255.255.0",
        static = { ip = "192.168.6.100", gateway = "192.168.6.1", mask = "255.255.255.0" },
      },
    }
  emu.macs = opts.macs or { "6C:DF:FB:00:CD:C6", "6C:DF:FB:00:CD:F8" }
  emu.hostname = opts.hostname or "controller.local"
  -- The order TOV GET SEARCH STATUS lists endpoints in, { ENC = { ids }, DEC = { ids } },
  -- where it is not by id.
  emu.searchOrder = opts.searchOrder or {}
  emu.gpio = {}
  -- A port keeps the last level driven on it, 1 at first, and shows it once it is an output.
  for port = 1, 4 do
    emu.gpio[port] = { direction = "In", level = 1, input = 1 }
  end
  for id, e in pairs(opts.encoders or { [1] = {}, [2] = {} }) do
    emu.encoders[id] = {
      type = e.type or "X4UH-UC-ETX",
      online = e.online ~= false,
      signal = e.signal ~= false,
      name = e.name or string.format("TX%d", id),
      version = e.version or "1.10.02",
      edid = e.edid or "DF000",
      ip = e.ip or string.format("169.254.10.%d", id),
      gateway = e.gateway or "169.254.1.1",
      mask = e.mask or "255.255.0.0",
      ipMode = e.ipMode or "Static",
      mac = e.mac or string.format("6C:DF:FB:00:10:%02X", id),
      audioInput = "HDMI",
      sac = e.sac or "ARC",
      guest = e.guest or { enabled = false, baudIndex = 9, bits = "8n1" },
      guestPortDown = e.guestPortDown == true,
      device = e.device,
    }
  end
  for id, d in pairs(opts.decoders or { [1] = {}, [2] = {} }) do
    local route = d.source or 0
    local fixed = d.fixed or { video = 0, audio = 0, ir = 0, serial = 0, usb = 0, cec = 0 }
    local routes = d.routes
    if not routes then
      routes = {}
      for _, field in pairs(SIGNAL_FIELDS) do
        routes[field] = fixed[field] ~= 0 and fixed[field] or route
      end
    end
    emu.decoders[id] = {
      type = d.type or "X4UH-KVM-ERX",
      online = d.online ~= false,
      hdmi = d.hdmi ~= false,
      name = d.name or string.format("RX%d", id),
      version = d.version or "1.10.02",
      ip = d.ip or string.format("169.254.20.%d", id),
      gateway = d.gateway or "169.254.1.1",
      mask = d.mask or "255.255.0.0",
      ipMode = d.ipMode or "Static",
      mac = d.mac or string.format("6C:DF:FB:00:20:%02X", id),
      mode = d.mode or "MX",
      resolution = 0,
      output = d.output ~= false,
      mute = false,
      sac = d.sac or "ARC",
      fixed = fixed,
      route = route,
      routes = routes,
      guest = d.guest or { enabled = false, baudIndex = 9, bits = "8n1" },
      guestPortDown = d.guestPortDown == true,
      device = d.device,
      wall = d.wall,
    }
  end
  return emu
end

--- Whether the controller runs firmware 1.10.01.
--- @private
function Emulator:_on1_10_01()
  return self.firmware:match("^1%.10%.01") ~= nil
end

--- The firmware version the greeting and the blocks other than TOV GET STATUS print.
--- @private
function Emulator:_version()
  return self.firmware:match("^[%d%.]+") or self.firmware
end

--- Switches a decoder as SWITCH does, as another client would.
--- @param id integer The decoder id.
--- @param encoder integer The encoder id, 0 to unpin a signal or clear the whole route.
--- @param signal string "ALL" for the whole route, or VIDEO, AUDIO, IR, RS232, USB or CEC.
function Emulator:switch(id, encoder, signal)
  local d = self.decoders[id]
  if signal == "ALL" then
    d.route = encoder
    for _, field in pairs(SIGNAL_FIELDS) do
      if d.fixed[field] == 0 then
        d.routes[field] = encoder
      end
    end
  else
    local field = SIGNAL_FIELDS[signal]
    d.fixed[field] = encoder
    d.routes[field] = encoder ~= 0 and encoder or d.route
  end
end

--- The TOV GET STATUS block.
function Emulator:statusBlock()
  local lines = { "ENC     Type            EDID    IP               NET/Sig" }
  for _, id in ipairs(sortedIds(self.encoders)) do
    local e = self.encoders[id]
    lines[#lines + 1] = string.format(
      "%03d     %-16s%-8s%-17s%-3s/%-3s",
      id,
      e.type,
      e.edid,
      padIp(e.ip),
      onOff(self:_reaches(e)),
      onOff(self:_hasSignal(e))
    )
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "DEC     Type            From    IP               NET/HDMI  Res  Mode"
  for _, id in ipairs(sortedIds(self.decoders)) do
    local d = self.decoders[id]
    local pair = string.format("%-3s/%s", onOff(self:_reaches(d)), onOff(d.hdmi))
    lines[#lines + 1] = string.format(
      "%03d     %-16s%03d     %-17s%-10s%02d   %s",
      id,
      d.type,
      d.route,
      padIp(d.ip),
      pair,
      d.resolution,
      d.mode == "VW" and d.wall and string.format("VW%02d", d.wall) or d.mode
    )
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "LAN     DHCP    IP              Gateway         SubnetMask"
  for _, port in ipairs(self.lan) do
    lines[#lines + 1] = string.format(
      "%-8s%-8s%-16s%-16s%s",
      port.name,
      onOff(port.dhcp),
      padIp(port.ip),
      padIp(port.gateway),
      padIp(port.mask)
    )
    if port.static then
      lines[#lines + 1] = string.format(
        "        (static:%s %s %s)",
        padIp(port.static.ip),
        padIp(port.static.gateway),
        padIp(port.static.mask)
      )
    end
  end
  for _, line in ipairs({
    "",
    "Telnet  SSH     HTTPS   LAN01 MAC           LAN02 MAC",
    string.format("0023    Off     Off     %s   %s", self.macs[1], self.macs[2]),
    "",
    "Domain Name",
    self.hostname,
    RULE,
    "",
  }) do
    lines[#lines + 1] = line
  end
  local head = table.concat({
    RULE,
    "              X4UH-CB Status Info",
    "              FW Version: " .. self.firmware,
    "",
    "Power\tIR\tBaud",
    "On \tOn \t57600 ",
  }, "\r\n")
  -- The empty line under the baud row ends in a bare LF.
  return head .. "\r\n\n" .. table.concat(lines, "\r\n")
end

--- Adds one endpoint's rows of a detail block.
--- @param kind string "ENC" or "DEC".
--- @param id integer The endpoint id.
--- @param lines string[] The block so far.
function Emulator:_detailRows(kind, id, lines)
  local rows
  if kind == "ENC" then
    local e = self.encoders[id]
    rows = {
      "ID    Type            Net    Sig   Ver      EDID   Aud   MCast   Name",
      string.format(
        "%03d   %-16s%-7s%-6s%-9s%-7s%-6sOn      %s",
        id,
        e.type,
        onOff(self:_reaches(e)),
        onOff(self:_hasSignal(e)),
        e.version,
        e.edid,
        e.audioInput,
        e.name
      ),
      "    >>Fix    Arc ",
      "             000 ",
      "    >>Sel    Arc ",
      "             000 ",
      "    >>SAC    SGEn/Br/Bit",
      string.format("      %-7s%s", e.sac, guestColumn(e)),
    }
  else
    local d = self.decoders[id]
    local f, r = d.fixed, d.routes
    rows = {
      "ID    Type            Net    HPD   Ver      Mode   Res   Rotate  Name",
      string.format(
        "%03d   %-16s%-7s%-6s%-9s%-7s%02d    0       %s",
        id,
        d.type,
        onOff(self:_reaches(d)),
        onOff(d.hdmi),
        d.version,
        d.mode,
        d.resolution,
        d.name
      ),
      "    >>Fix    Vid /Aud /IR  /Ser /USB /CEC   MCast Video Mute",
      string.format(
        "             %03d /%03d /%03d /%03d /%03d /%03d   On    %-6s%s",
        f.video,
        f.audio,
        f.ir,
        f.serial,
        f.usb,
        f.cec,
        onOff(d.output),
        onOff(d.mute)
      ),
      "    >>Sel    Vid /Aud /IR  /Ser /USB /CEC ",
      string.format("             %03d /%03d /%03d /%03d /%03d /%03d ", r.video, r.audio, r.ir, r.serial, r.usb, r.cec),
      "    >>SAC    OSP   SGEn/Br/Bit",
      string.format("      %-7s4     %s", d.sac, guestColumn(d)),
    }
  end
  local endpoint = (kind == "ENC" and self.encoders or self.decoders)[id]
  for _, row in ipairs(rows) do
    lines[#lines + 1] = row
  end
  for _, row in ipairs({
    "    >>Pin    IOVOL/IODIR/IODAT IRVOL RLY   PHY",
    "      (1)    12    Out   0     12    Open  Copper",
    "      (2)    12    Out   0           Open",
    "    >>IM     MAC",
    string.format("      %-7s%s", endpoint.ipMode, endpoint.mac),
    "    >>IP               GW               SM",
    string.format("      %s  %s  %s", padIp(endpoint.ip), padIp(endpoint.gateway), padIp(endpoint.mask)),
  }) do
    lines[#lines + 1] = row
  end
end

--- The TOV GET DEC|ENC n STATUS block.
--- @param kind string "ENC" or "DEC".
--- @param ids integer|integer[] The endpoint, or every endpoint the block holds.
function Emulator:detailBlock(kind, ids)
  if type(ids) ~= "table" then
    ids = { ids }
  end
  local lines = {
    RULE,
    string.format("              X4UH-CB %s Info", kind == "ENC" and "Encoder" or "Decoder"),
    "              FW Version: " .. self:_version(),
    "",
  }
  for index, id in ipairs(ids) do
    if index > 1 then
      lines[#lines + 1] = ""
    end
    self:_detailRows(kind, id, lines)
  end
  lines[#lines + 1] = RULE
  lines[#lines + 1] = ""
  return table.concat(lines, "\r\n")
end

--- The TOV GET GPIO n STATUS block: an input's Set column is a dash, an
--- output's its level.
--- @param port integer The GPIO port, or 0 for all four.
function Emulator:gpioBlock(port)
  local lines = {
    RULE,
    "              X4UH-CB GPIO Info",
    "              FW Version: " .. self:_version(),
    "",
    "GPIO   DIR    Set   Get",
  }
  for each = port == 0 and 1 or port, port == 0 and 4 or port do
    local gpio = self.gpio[each]
    local set = gpio.direction == "In" and "-" or tostring(gpio.level)
    lines[#lines + 1] = string.format("%02d     %-7s%-6s%d", each, gpio.direction, set, gpio.input)
  end
  lines[#lines + 1] = RULE
  lines[#lines + 1] = ""
  return table.concat(lines, "\r\n")
end

--- The TOV GET SEARCH STATUS block.
function Emulator:searchBlock()
  local function rows(kind, endpoints)
    local ids, listed = {}, {}
    for _, id in ipairs(self.searchOrder[kind] or {}) do
      if endpoints[id] then
        ids[#ids + 1] = id
        listed[id] = true
      end
    end
    for _, id in ipairs(sortedIds(endpoints)) do
      if not listed[id] then
        ids[#ids + 1] = id
      end
    end
    local out = { "Index   IP               MAC                ID" }
    for index, id in ipairs(ids) do
      local endpoint = endpoints[id]
      out[#out + 1] = string.format("%03d     %-17s%-19s%03d", index, padIp(endpoint.ip), endpoint.mac, id)
    end
    return table.concat(out, "\r\n")
  end
  -- The empty line under the title ends in a bare LF.
  return RULE
    .. "\r\n              Search Device Result Info\r\n\n"
    .. table.concat({
      "==New Encoder",
      "None",
      "",
      "==System Control Encoder",
      rows("ENC", self.encoders),
      "",
      "==New Decoder",
      "None",
      "",
      "==System Control Decoder",
      rows("DEC", self.decoders),
      RULE,
      "",
    }, "\r\n")
end

--- The TOV GET WALL nn STATUS block. A wall is the decoders made with its number, in
--- one row, and the one preset a new wall has, which shows encoder 1 across them.
--- @param wall integer|nil The wall's number; 0 or nil for every wall.
function Emulator:wallBlock(wall)
  local lines = {
    RULE,
    "              X4UH-CB Video Wall Info",
    "              FW Version: " .. self:_version(),
    "",
  }
  for number = 1, 9 do
    local ids = self:_wallDecoders(number)
    if #ids > 0 and (wall == number or (wall or 0) == 0) then
      local outputs, screens = {}, {}
      for index, id in ipairs(ids) do
        outputs[index] = string.format("%03d", id)
        screens[index] = string.format("H%02dV01", index)
      end
      for _, line in ipairs({
        "VW  Col    Row    CfgSel  Name",
        string.format("%02d  %02d     01     01      NULL", number, #ids),
        "    OutID",
        "    " .. table.concat(outputs, " "),
        "    Cfg    Name",
        "    01     Preset 1",
        "           Class  From    Screen",
        "           A      001     " .. table.concat(screens, " "),
      }) do
        lines[#lines + 1] = line
      end
    end
  end
  if #lines == 4 then
    lines[#lines + 1] = "No Video Wall"
  end
  lines[#lines + 1] = RULE
  lines[#lines + 1] = ""
  return table.concat(lines, "\r\n")
end

--- Sends command-line output to every client at the command line.
--- @param text string The output.
--- @param alone boolean|nil True when it arrives as a read of its own.
function Emulator:emit(text, alone)
  for _, listener in ipairs(self.listeners) do
    listener(text, alone)
  end
end

--- Prints command-line output behind whatever is already on its way.
--- @param text string The output; "" when only `after` is wanted.
--- @param opts table|nil { delayMs = how long it takes, alone = a read of its own, after = fn called once it is out }
function Emulator:_print(text, opts)
  opts = opts or {}
  local entry = { ready = false }
  table.insert(self.printing, entry)
  -- Timers and not the clock keep the order: a test can set the clock back.
  local function ready()
    entry.ready = true
    while self.printing[1] and self.printing[1].ready do
      local first = table.remove(self.printing, 1)
      first.run()
    end
  end
  function entry.run()
    if text ~= "" then
      self:emit(text, opts.alone)
    end
    if opts.after then
      opts.after()
    end
  end
  if (opts.delayMs or 0) > 0 then
    C4:SetTimer(opts.delayMs, ready)
  else
    ready()
  end
end

--- Echoes what a client typed.
--- @param typed string The characters typed.
--- @param ending string What follows them: "\r\n" for the CR that ended the line.
function Emulator:_echo(typed, ending)
  if not self.echo then
    return
  end
  if self.echo == "fragments" then
    for _, size in ipairs(ECHO_FRAGMENTS) do
      if #typed <= size then
        break
      end
      self:_print(typed:sub(1, size), { alone = true })
      typed = typed:sub(size + 1)
    end
  end
  if typed .. ending ~= "" then
    self:_print(typed .. ending)
  end
end

--- Finds EXITGUEST in bytes received in guest mode, by the rule in `exitMatch`.
--- @param guest table The guest mode they arrived in; `line` is its unfinished line.
--- @param conn table The client that sent them; `guestTail` is the end of what it sent before.
--- @param data string One write's bytes.
--- @return string forwarded The bytes that go out of the port.
--- @return string|nil rest What followed the token, or nil when guest mode goes on.
--- @return string|nil token The token, or the end of it, which goes out of the port as well.
function Emulator:_scanGuest(guest, conn, data)
  local match = self.exitMatch
  if match == "anywhere" then
    local tail = conn.guestTail or ""
    local seen = (tail .. data):upper()
    local start, finish = seen:find("EXITGUEST", 1, true)
    if start then
      conn.guestTail = nil
      local from, to = math.max(1, start - #tail), finish - #tail
      return data:sub(1, from - 1), data:sub(to + 1), data:sub(from, to)
    end
    conn.guestTail = seen:sub(-8)
  elseif match == "write" then
    if data:sub(1, 9) == "EXITGUEST" then
      return "", data:sub(10), data:sub(1, 9)
    end
  elseif match == "line" then
    -- Line buffered: a line goes out of the port when its CR arrives.
    guest.line = (guest.line or "") .. data
    local forwarded = {}
    while true do
      local line, rest = guest.line:match("^(.-)\r(.*)$")
      if not line then
        return table.concat(forwarded), nil
      end
      guest.line = rest
      if line == "EXITGUEST" then
        guest.line = nil
        return table.concat(forwarded), rest, line
      end
      forwarded[#forwarded + 1] = line .. "\r"
    end
  end
  return data, nil
end

--- Whose guest mode the bytes being handled are subject to: the command line's,
--- or with `guestScope = "session"` that of the client that sent them.
--- @return table owner The holder of the `guest` field.
function Emulator:_guestOwner()
  if self.guestScope == "session" and self.writer then
    return self.writer
  end
  return self.console
end

--- What the command line prints for a reply, and the prompt after it.
--- @param response string The reply text: "" for none, a block when it ends in CR LF.
--- @param trait string|nil "tight" for a block with no empty line in front of it,
---   "close" for the empty line a connection is closed on.
--- @return string body What is printed in front of the prompt.
--- @return string prompt The prompt, with what belongs to it.
--- @return boolean block Whether the reply is a block.
function Emulator:_frame(response, trait)
  if trait == "close" then
    return "", "\r\n" .. PROMPT, false
  end
  if response == "" then
    return "", self.blankPrefix .. PROMPT, false
  end
  if response:sub(-2) == "\r\n" then
    local lead = (self.echo and trait ~= "tight") and "\r\n" or ""
    return lead .. response, "\r\n" .. PROMPT, true
  end
  return response .. "\r\n" .. (self.blankBeforePrompt and "\r\n" or ""), PROMPT, false
end

--- Closes a client's connection from the controller's side, once what is on its
--- way to it has been printed.
--- @param conn table|nil The client; the one whose bytes are being handled when nil.
function Emulator:_hangUp(conn)
  conn = conn or self.writer
  self:_print("", {
    after = function()
      if conn and conn.hangUp then
        conn:hangUp()
      end
    end,
  })
end

--- Reads what one client typed at the prompt, up to the end of its first line.
--- @param conn table The client.
--- @param data string What it sent.
--- @return string rest What followed that line.
function Emulator:_type(conn, data)
  conn.guestTail = nil
  local cr = data:find("\r", 1, true)
  local typed = ((cr and data:sub(1, cr - 1) or data):gsub("\n", ""))
  local rest = cr and data:sub(cr + 1) or ""
  -- What is typed past the longest line is neither kept nor echoed.
  typed = typed:sub(1, math.max(0, MAX_LINE - #(conn.input or "")))
  conn.input = (conn.input or "") .. typed
  -- A tab separates words, but is not echoed.
  local shown = typed:gsub("\t", "")
  if self.unresponsive then
    if cr then
      conn.input = ""
    end
    return rest
  end
  if not cr then
    self:_echo(shown, "")
    return rest
  end
  local line = conn.input
  conn.input = ""
  self:_echo(shown, "\r\n")
  local response, trait = self:handle(line, self.console)
  local after = nil
  if trait == "close" then
    after = function()
      if conn.hangUp then
        conn:hangUp()
      end
    end
  end
  if response == nil then
    if after then
      self:_print("", { after = after })
    end
    return rest
  end
  local body, prompt, block = self:_frame(response, trait)
  local delay = self.answerDelayMs
  if self.statusDelayMs and line:upper():match("^%s*TOV GET STATUS") then
    delay = self.statusDelayMs
  end
  local command = line:gsub("\t", " "):upper()
  local irWords = command:match("^%s*TOV SET %u+ %d+ IR SEND (.+)$")
  if command:match("^%s*TOV SET %u+ %d+ IR SEND") and #line > MAX_IR_LINE then
    delay = IR_REFUSAL_MS
  -- 16 burst pairs are 32 words, behind the Pronto header's 4.
  elseif irWords and select(2, irWords:gsub("%S+", "")) > 36 then
    delay = self.longIrDelayMs
  end
  if block and self.promptDelayMs > 0 then
    self:_print(body, { delayMs = delay })
    self:_print(prompt, { delayMs = delay + self.promptDelayMs, after = after })
  else
    self:_print(body .. prompt, { delayMs = delay, after = after })
  end
  return rest
end

--- Feeds bytes from a client to the command line. In guest mode they go out of
--- the endpoint's RS-232 port instead, up to the EXITGUEST token.
--- @param data string One write's bytes.
function Emulator:receive(data)
  local conn = self.writer or self.port
  if self.held then
    table.insert(self.held, { writer = self.writer, data = data })
    return
  end
  local owner = self:_guestOwner()
  while data ~= "" do
    local guest = owner.guest
    if guest then
      if self.unresponsive then
        return
      end
      local forwarded, rest, token = self:_scanGuest(guest, conn, data)
      if forwarded ~= "" then
        table.insert(self.serialSends, { kind = guest.kind, id = guest.id, data = forwarded, guest = true })
        self:_toDevice(guest.kind, guest.id, forwarded)
      end
      if not rest then
        return
      end
      if self.exitInGuest == "refuse" then
        self:_hangUp(conn)
        return
      end
      owner.guest = nil
      self:_toDevice(guest.kind, guest.id, token)
      if self.exitInGuest == "close" then
        self:_hangUp(conn)
        return
      end
      if self.promptAfterExit then
        local body, prompt = self:_frame("[SUCCESS]Exit guest.")
        self:_print(body .. prompt, { delayMs = self.answerDelayMs })
      else
        self:_print("\r\n[SUCCESS]Exit guest.\r\n", { delayMs = self.answerDelayMs })
      end
      data = rest
    else
      data = self:_type(conn, data)
    end
  end
end

--- Handles one command line.
--- @param line string The command, without CR.
--- @param conn table The command line's state (a pending RESET question).
--- @return string|nil response The reply text before the prompt: "" for the prompt alone, a block
---   when it ends in CR LF, or nil for no reply and no prompt.
--- @return string|nil trait "tight" for a block with no empty line in front of it, "close" when
---   the sender's connection is closed after the reply.
function Emulator:handle(line, conn)
  table.insert(self.log, line)
  local text = line:gsub("\t", " "):gsub("^%s+", ""):gsub("%s+$", "")
  local upper = text:upper()
  if upper == "" then
    if self.answerBlank then
      return ""
    end
    return nil
  end
  if not self.executes then
    return nil
  end
  if conn.pendingReset then
    conn.pendingReset = false
    if upper == "NO" then
      return "[SUCCESS]RESET process ignored."
    end
    if upper == "YES" then
      -- The reference gives a confirmed reset no reply, only that it can end the
      -- session. Nothing here is reset.
      return nil, "close"
    end
    return "[ERROR]Error answer, RESET process ignored."
  end
  local first = upper:match("^%S+")
  if first == "EXITGUEST" then
    if self.exitAtPrompt == "close" then
      return "", "close"
    end
    if upper ~= "EXITGUEST" then
      return "[ERROR]Command not found."
    end
    if self.exitAtPrompt == "silent" then
      return ""
    end
    return self.exitAtPrompt == "error" and "[ERROR]Command not found." or "[SUCCESS]Exit guest."
  end
  if first == "?" or first == "HELP" then
    return self.help or HELP
  end
  if RESET_SCOPES[upper] then
    conn.pendingReset = true
    return string.format(
      'Sure to RESET %s to default settings? Type "Yes" after next prompt to confirm...',
      RESET_SCOPES[upper]
    )
  end
  if upper:match("^TOV SET RESET ") then
    return unknown("HELP")
  end
  if upper:match("^TOV GET STATUS") then
    return self:statusBlock()
  end
  local object, query = upper:match("^TOV GET (%S+)%s*(.*)$")
  if object == "ENC" or object == "DEC" then
    local id = tonumber(query:match("^(%d+) STATUS"))
    if not id then
      return unknown(object)
    end
    local endpoints = object == "ENC" and self.encoders or self.decoders
    local ids = id == 0 and sortedIds(endpoints) or { endpoints[id] and id }
    if #ids == 0 then
      return string.format("[ERROR]%s %03d does not exist.", object == "ENC" and "Encoder" or "Decoder", id)
    end
    return self:detailBlock(object, ids)
  end
  if object == "GPIO" then
    -- Words after the last one are ignored. Port 0 is all four.
    local port, what = query:match("^(%d+) (%u+)")
    port = tonumber(port)
    if what == "LEVEL" or what == "STATUS" then
      if port ~= 0 and not self.gpio[port] then
        return "[ERROR]Param range error."
      end
      if what == "STATUS" then
        return self:gpioBlock(port)
      end
      if port == 0 then
        local levels = {}
        for each = 1, 4 do
          levels[each] = tostring(self.gpio[each].input)
        end
        return "[SUCCESS]Get all GPIO real input level: " .. table.concat(levels, " ") .. "."
      end
      return string.format("[SUCCESS]Get GPIO %02d real input level %d.", port, self.gpio[port].input)
    end
  end
  if object == "SEARCH" and query:match("^STATUS") then
    return self:searchBlock(), "tight"
  end
  if object == "WALL" then
    local wall = tonumber(query:match("^(%d+) STATUS"))
    if wall then
      -- Wall 0 prints the same block as the others.
      if wall > 9 then
        return "[ERROR]Video wall index range: 1~9."
      end
      return self:wallBlock(wall)
    end
  end
  if upper == "TOV GET" or (object and not GET_OBJECTS[object]) then
    if self.wording == "reference" then
      return unknown("GET")
    end
    return '[ERROR]Unknown parameter. Type "HELP" for more reference.'
  end
  local setKind, setId, args = upper:match("^TOV SET (%u+) (%d+) (.*)$")
  if setKind == "DEC" or setKind == "ENC" then
    return self:_setEndpoint(setKind, tonumber(setId), args, text, #line)
  end
  -- The PRESET and NETWORK commands are not implemented, so a valid one gets its
  -- family's error as well.
  local family = upper:match("^TOV SET (%S+)")
  if family == "ENC" or family == "DEC" or family == "NETWORK" then
    return unknown(family)
  end
  local port, keyword, value = upper:match("^TOV SET GPIO (%d+) (%u+) (%S+)$")
  if keyword == "LEVEL" or keyword == "DIR" then
    port = tonumber(port)
    if port > 4 then
      return "[ERROR]Param range error."
    end
    if keyword == "LEVEL" and GPIO_LEVELS[value] then
      if self.gpio[port] then
        -- Driving a level makes an input an output.
        self.gpio[port].level = GPIO_LEVELS[value]
        self.gpio[port].direction = "Out"
      end
      return string.format("[SUCCESS]Set GPIO %02d output level %d.", port, GPIO_LEVELS[value])
    end
    if keyword == "DIR" and GPIO_DIRECTIONS[value] then
      for each = port == 0 and 1 or port, port == 0 and 4 or port do
        self.gpio[each].direction = GPIO_DIRECTIONS[value]
      end
      local word = value == "IN" and "input" or "output"
      if port == 0 then
        return string.format("[SUCCESS]Set all GPIO as %s port.", word)
      end
      return string.format("[SUCCESS]Set GPIO %02d as %s port.", port, word)
    end
    return unknown("SET GPIO")
  end
  local wall, preset = upper:match("^TOV APPLY WALL (%d+) PRESET (%d+)$")
  if wall then
    wall, preset = tonumber(wall), tonumber(preset)
    if wall < 1 or wall > 9 then
      return "[ERROR]Video wall index range: 1~9."
    end
    local ids = self:_wallDecoders(wall)
    if #ids == 0 then
      return string.format("[ERROR]Video wall %d does not exist.", wall)
    elseif preset ~= 1 then
      return string.format("[ERROR]Video wall %d config %d does not exist.", wall, preset)
    end
    for _, id in ipairs(ids) do
      self:_joinWall(id)
    end
    return "[SUCCESS]Apply preset: Preset 1."
  end
  if upper == "TOV SET" or upper:match("^TOV SET %S") then
    return '[ERROR]Unknown parameter. Type "HELP" for more reference.'
  end
  return "[ERROR]Command not found."
end

--- The decoders assigned to a video wall.
--- @private
--- @param wall integer The wall number.
--- @return integer[] ids
function Emulator:_wallDecoders(wall)
  local ids = {}
  for _, id in ipairs(sortedIds(self.decoders)) do
    if self.decoders[id].wall == wall then
      ids[#ids + 1] = id
    end
  end
  return ids
end

--- Puts a decoder in video-wall mode, where every signal follows the wall's source.
--- @private
--- @param id integer The decoder id.
function Emulator:_joinWall(id)
  local decoder = self.decoders[id]
  decoder.mode, decoder.route = "VW", 1
  for _, field in pairs(SIGNAL_FIELDS) do
    decoder.routes[field] = 1
  end
end

--- Handles TOV SET ENC|DEC <id> <args>.
--- @param kind string "ENC" or "DEC".
--- @param id integer The endpoint id, or 0 for every endpoint of the kind.
--- @param args string What follows the id, in capitals.
--- @param text string The whole command as it was typed.
--- @param length integer How long the line was as it was typed.
--- @return string|nil response The reply text, or nil for no reply at all.
function Emulator:_setEndpoint(kind, id, args, text, length)
  local endpoints = kind == "ENC" and self.encoders or self.decoders
  local noun = kind == "ENC" and "encoder" or "decoder"
  if id ~= 0 then
    if not endpoints[id] then
      return string.format("[ERROR]%s %03d does not exist.", noun:gsub("^%l", string.upper), id)
    end
    return self:_setOne(kind, id, args, text, length)
  end
  if args == "GUEST" then
    return "[ERROR]Command does not support setting all " .. noun .. "s."
  end
  local said, errors, done = {}, {}, nil
  for _, targetId in ipairs(sortedIds(endpoints)) do
    local reply = self:_setOne(kind, targetId, args, text, length)
    local encoder, signal = (args .. " "):match("^SWITCH (%d+) (%u+%d*) ")
    if encoder and reply:find(" is offline", 1, true) then
      -- It prints the refusal and keeps the route all the same.
      self:switch(targetId, tonumber(encoder), signal)
    end
    if reply:match("^%[SUCCESS%]") then
      done = reply:gsub(string.format("%s %03d", noun, targetId), "all " .. noun .. "s")
    elseif not said[reply] then
      said[reply] = true
      errors[#errors + 1] = reply
    end
  end
  if not done and errors[1]:find("not assign to video wall", 1, true) then
    return "[ERROR]No decoder assigned to video wall."
  end
  errors[#errors + 1] = done
  return table.concat(errors, "\r\n")
end

--- Runs TOV SET ENC|DEC on one endpoint, which is there.
--- @private
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @param args string What follows the id, in capitals.
--- @param text string The whole command as it was typed.
--- @param length integer How long the line was as it was typed.
--- @return string|nil response The reply text, or nil for no reply at all.
function Emulator:_setOne(kind, id, args, text, length)
  local endpoint = (kind == "ENC" and self.encoders or self.decoders)[id]
  local noun = kind == "ENC" and "encoder" or "decoder"
  if not self:_reaches(endpoint) and not args:match("^OUTPUT ON") and not args:match("^OUTPUT OFF") then
    return string.format("[ERROR]%s %03d is offline.", noun:gsub("^%l", string.upper), id)
  end
  -- Where a word ends in one of these, the rest of the line is ignored.
  local words = args .. " "
  if kind == "DEC" then
    local encoder, signal = words:match("^SWITCH (%d+) (%u+%d*) ")
    if encoder then
      encoder = tonumber(encoder)
      if signal ~= "ALL" and not SIGNAL_FIELDS[signal] then
        return unknown(kind)
      end
      if encoder ~= 0 and not self.encoders[encoder] then
        return string.format("[ERROR]Encoder %03d does not exist.", encoder)
      end
      if endpoint.mode == "VW" then
        return string.format("[ERROR]Decoder %03d can not change source in vw mode.", id)
      end
      -- ALL switches such a decoder, its RS-232 too, as a controller did.
      if signal == "RS232" and encoder ~= 0 and endpoint.guest.enabled then
        return string.format("[ERROR]Decoder %03d can not change source in guest mode.", id)
      end
      self:switch(id, encoder, signal)
      if self.wording == "reference" then
        local word = signal == "ALL" and "" or REFERENCE_WORDS[signal] .. " "
        return string.format("[SUCCESS]Set decoder %03d %sfrom encoder %03d.", id, word, encoder)
      end
      if signal == "ALL" then
        if encoder == 0 then
          return string.format("[SUCCESS]Set decoder %03d VARSUC unselect encoder.", id)
        end
        return string.format("[SUCCESS]Set decoder %03d from encoder %03d.", id, encoder)
      end
      if encoder == 0 then
        return string.format("[SUCCESS]Set decoder %03d unlocking %s signals.", id, SIGNAL_WORDS[signal])
      end
      return string.format("[SUCCESS]Set decoder %03d %s from encoder %03d.", id, SIGNAL_WORDS[signal], encoder)
    end
    local output = words:match("^OUTPUT (%u+) ")
    if output == "ON" or output == "OFF" then
      endpoint.output = output == "ON"
      return string.format("[SUCCESS]Set decoder %03d output %s.", id, output:lower())
    end
    local mute = words:match("^OUTPUT MUTE (%u+) ")
    if mute == "ON" or mute == "OFF" then
      endpoint.mute = mute == "ON"
      return string.format("[SUCCESS]Set decoder %03d output mute %s.", id, mute:lower())
    end
    local osd = words:match("^OUTPUT OSD (%u+) ")
    if osd == "ON" or osd == "OFF" then
      return string.format("[SUCCESS]%s OSD on decoder %03d.", osd == "ON" and "Show" or "Hide", id)
    end
    local resolution = tonumber(words:match("^OUTPUT RESOLUTION (%d+) "))
    if resolution then
      if not RESOLUTIONS[resolution + 1] then
        return '[ERROR]DEC param out of range. Type "HELP" for more reference.'
      end
      -- The status blocks show the old resolution for about a second.
      C4:SetTimer(1000, function()
        endpoint.resolution = resolution
      end)
      return string.format("[SUCCESS]Set decoder %03d resolution to %s.", id, RESOLUTIONS[resolution + 1])
    end
    local mode = words:match("^MODE (%u+) ")
    if mode == "MX" or mode == "VW" then
      if mode == "VW" and not endpoint.wall then
        return string.format("[ERROR]Decoder %03d not assign to video wall.", id)
      end
      endpoint.mode = mode
      if mode == "VW" then
        for _, field in pairs(SIGNAL_FIELDS) do
          endpoint.fixed[field] = 0
        end
        self:_joinWall(id)
      end
      return string.format("[SUCCESS]Set decoder %03d to %s mode.", id, mode == "VW" and "video wall" or "matrix")
    end
  else
    local input = words:match("^AUDIO INPUT (%u+) ")
    if input == "HDMI" or input == "ANA" then
      endpoint.audioInput = input
      return string.format("[SUCCESS]Set encoder %03d audio select %s.", id, AUDIO_INPUTS[input])
    end
    local decoder = tonumber(args:match("^EDID COPY (%d+)$"))
    if decoder then
      -- The EDID comes from the display on the decoder.
      local source = self.decoders[decoder]
      if source and not self:_reaches(source) then
        return string.format("[ERROR]Decoder %03d is offline.", decoder)
      elseif not (source and source.hdmi) then
        return string.format("[ERROR]Decoder %03d not connect.", decoder)
      end
      endpoint.edid = string.format("CP%03d", decoder)
      endpoint.edidCopiedAt = Local.now()
      return string.format("[SUCCESS]Copy decoder %03d edid to encoder %03d.", decoder, id)
    end
    -- The other defaults were never set, so what names them is not known.
    if tonumber(args:match("^EDID DEFAULT (%d+)$")) == 0 then
      endpoint.edid = "DF000"
      return string.format("[SUCCESS]Set encoder %03d edid with default edid: 1080P,Stereo Audio 2.0 SDR.", id)
    end
  end
  local code = args:match("^IR SEND (.+)$") or (args == "IR SEND" and "")
  if code then
    if length > MAX_IR_LINE then
      return "[ERROR]IR data format is illegal."
    end
    table.insert(self.irSends, { kind = kind, id = id, words = code })
    return string.format("[SUCCESS]Send IR data to %s %03d done.", noun, id)
  end
  local form, message = args:match("^SENDGUEST (%u+) ?(.*)$")
  if (form == "HEX" or form == "ASCII") and self.sendGuest ~= "reject" then
    if not endpoint.guest.enabled then
      return enableFirst(kind, id, "ON GUEST")
    end
    if #message > MAX_SENDGUEST then
      return "[ERROR]The data length exceeds 200 bytes."
    end
    local data
    if form == "HEX" then
      data = {}
      for byte in message:gsub("%s", ""):gmatch("%x%x?") do
        data[#data + 1] = string.char(tonumber(byte, 16))
      end
      data = table.concat(data)
    else
      -- The message as it was typed, not in capitals.
      data = text:sub(#text - #message + 1)
    end
    if data ~= "" then
      table.insert(self.serialSends, { kind = kind, id = id, data = data })
      self:_toDevice(kind, id, data)
    end
    return string.format("[SUCCESS]Set %s %03d serial guest message success.", noun, id)
  end
  local cec = args:match("^CEC SEND (.+)$")
  if cec then
    table.insert(self.cecSends, { kind = kind, id = id, bytes = cec })
    return string.format("[SUCCESS]Send CEC data to %s %03d done.", noun, id)
  end
  local state, baud, bits = args:match("^GUEST (%u+) BR (%d+) BIT (%w+)$")
  if state == "ON" or state == "OFF" then
    if tonumber(baud) > 9 then
      return "[ERROR]Baudrate value error."
    end
    local dataBits = tonumber(bits:match("^%d"))
    if not dataBits or dataBits < 5 or dataBits > 8 then
      return "[ERROR]Data bits: 5~8."
    end
    endpoint.guest = { enabled = state == "ON", baudIndex = tonumber(baud), bits = bits:lower() }
    endpoint.listenerBackAt = Local.now() + (self:_on1_10_01() and 1000 or 200)
    return "[SUCCESS]Set serial guest mode config done."
  end
  if args == "GUEST" then
    if not endpoint.guest.enabled then
      return enableFirst(kind, id, kind == "ENC" and "GUEST ON" or "ON GUEST")
    end
    if endpoint.guestPortDown or Local.now() < (endpoint.listenerBackAt or 0) then
      return string.format("[ERROR]Connect to %s %03d guest port 6752 failed.", noun, id)
    end
    local owner = self:_guestOwner()
    owner.guest = { kind = kind, id = id }
    if owner ~= self.console then
      self.guestClients[owner] = true
    end
    return nil
  end
  if args == "REBOOT" then
    local reboot = self.rebootMs
    if reboot then
      C4:SetTimer(reboot.offline, function()
        self:setOnline(kind, id, false)
      end)
      C4:SetTimer(reboot.online, function()
        self:setOnline(kind, id, true)
      end)
    end
    return string.format("[SUCCESS]Set %s %03d reboot and apply all the new config.", noun, id)
  end
  local seconds = tonumber(words:match("^LED ON (%d+) "))
  if seconds then
    return string.format("[SUCCESS]Flash power LED on %s %03d and keep %d seconds.", noun, id, seconds)
  end
  local relay, contact = args:match("^RELAY (%d+) (%u+)$")
  if relay and relay ~= "1" and relay ~= "2" then
    return "[ERROR]IO number error."
  end
  if contact == "OPEN" or contact == "CLOSE" then
    return string.format("[SUCCESS]Set %s %03d Relay %s %s.", noun, id, relay, contact:lower())
  end
  local pin, level = args:match("^IO (%d+) OUT (%d+)$")
  if pin and pin ~= "1" and pin ~= "2" then
    return "[ERROR]IO number error."
  end
  if level == "0" or level == "1" then
    return string.format("[SUCCESS]Set %s %03d IO %s output level %s.", noun, id, pin, level)
  end
  return unknown(kind)
end

--- Bytes from the device on an endpoint's RS-232 port. Only a client in guest
--- mode for that port hears them.
--- @param kind string "ENC" or "DEC".
--- @param id integer The endpoint id.
--- @param bytes string The bytes.
function Emulator:fromPort(kind, id, bytes)
  local reply = { kind = kind, id = id, data = bytes, heard = false }
  table.insert(self.portReplies, reply)
  local function here(guest)
    return guest ~= nil and guest.kind == kind and guest.id == id
  end
  if self.guestScope == "session" then
    for client in pairs(self.guestClients) do
      if here(client.guest) and client.hear then
        reply.heard = true
        client:hear(bytes)
      end
    end
  elseif here(self.console.guest) then
    reply.heard = true
    self:_print(bytes)
  end
end

--- Hands bytes that left a port to the device on it, which answers a little later.
--- @private
--- @param kind string "ENC" or "DEC".
--- @param id integer The endpoint id.
--- @param bytes string What left the port.
function Emulator:_toDevice(kind, id, bytes)
  local endpoint = (kind == "ENC" and self.encoders or self.decoders)[id]
  local device = endpoint and endpoint.device
  if not device then
    return
  end
  local answer = device == "echo" and bytes or device(bytes)
  if answer and answer ~= "" then
    C4:SetTimer(self.deviceDelayMs, function()
      self:fromPort(kind, id, answer)
    end)
  end
end

--- Sets an endpoint's reachability.
function Emulator:setOnline(kind, id, online)
  local endpoint = (kind == "ENC" and self.encoders or self.decoders)[id]
  if endpoint then
    endpoint.online = online
  end
end

--- The controller's network is back after being down: it lists every endpoint
--- offline, and refuses what it refuses for an offline one, until it has found them.
--- @param ms number|nil How long from now; `networkReturnMs` by default.
function Emulator:networkReturned(ms)
  self.endpointsBackAt = Local.now() + (ms or self.networkReturnMs)
end

--- Cuts the controller's network with its connections left open. What its clients
--- write from then on reaches it when the network returns, as TCP sends it again.
function Emulator:cutNetwork()
  self.held = {}
end

--- Ends cutNetwork().
--- @param ms number|nil As for networkReturned().
function Emulator:restoreNetwork(ms)
  local held = self.held
  self.held = nil
  self:networkReturned(ms)
  for _, write in ipairs(held) do
    self.writer = write.writer
    self:receive(write.data)
  end
  self.writer = nil
end

--- Whether the controller reaches an endpoint.
--- @private
--- @param endpoint table The endpoint.
--- @return boolean reached
function Emulator:_reaches(endpoint)
  return endpoint.online and Local.now() >= self.endpointsBackAt
end

--- Whether an encoder has a signal from its source, which drops it for some seconds
--- to read an EDID that was copied to the encoder. An offline endpoint still reads
--- the signal or display it had.
--- @private
--- @param encoder table The encoder.
--- @return boolean signal
function Emulator:_hasSignal(encoder)
  local timing, since = self.edidSignalMs, Local.now() - (encoder.edidCopiedAt or -math.huge)
  local reading = timing and since >= timing.off and since < timing.on
  return encoder.signal and not reading
end

--- Removes an endpoint from the system (as TOV SET ... DELETE would).
function Emulator:remove(kind, id)
  (kind == "ENC" and self.encoders or self.decoders)[id] = nil
end

--------------------------------------------------------------------------------
-- Fake TCP client
--------------------------------------------------------------------------------

--- Replaces C4:CreateTCPClient with clients connected to the emulator. Replies
--- arrive through the virtual clock after `latencyMs`.
--- @param emu table The emulator.
--- @param opts table|nil { latencyMs = 5, refuse = false, separateReads = false }
--- @return table net { clients = {...}, restore = fn, refuse = bool, separateReads = bool, connect = fn },
---   and `silent` to set for an address nothing answers on.
function Fixtures.network(emu, opts)
  opts = opts or {}
  local net = {
    clients = {},
    refuse = opts.refuse == true,
    latencyMs = opts.latencyMs or 5,
    separateReads = opts.separateReads == true,
  }
  local real = C4.CreateTCPClient

  --- Queues something for a client: a read, or the controller closing its connection.
  local function queue(client, entry)
    table.insert(client.reads, entry)
    C4:SetTimer(net.latencyMs, function()
      for index, queued in ipairs(client.reads) do
        if queued == entry then
          table.remove(client.reads, index)
          break
        end
      end
      if not client.open then
        return
      end
      if entry.close then
        client:drop()
      elseif client.onRead then
        client.greetingEnd = entry.greetingEnd
        client.onRead(client, entry.text)
        client.greetingEnd = nil
      end
    end)
  end

  -- Like a real socket, everything sent within one latency window arrives as one
  -- read, so a reply and the prompt after the next one can share a line.
  local function deliver(client, text, alone, greeting)
    -- Each thing the controller prints can arrive as a read of its own.
    alone = alone or net.separateReads
    local last = client.reads[#client.reads]
    if last and last.joins and not alone then
      last.text = last.text .. text
      if greeting then
        last.greetingEnd = #last.text
      end
      return
    end
    if last then
      last.joins = false
    end
    queue(client, { text = text, joins = not alone, greetingEnd = greeting and #text or nil })
  end

  --- Reads client bytes as a Telnet server does: a doubled 0xFF is one data byte,
  --- and any other 0xFF starts a command that is consumed with its operands.
  local function unframe(data)
    local out, i = {}, 1
    while i <= #data do
      local byte = data:byte(i)
      if byte ~= 255 then
        out[#out + 1] = string.char(byte)
        i = i + 1
      elseif data:byte(i + 1) == 255 then
        out[#out + 1] = "\255"
        i = i + 2
      elseif (data:byte(i + 1) or 0) >= 251 and data:byte(i + 1) <= 254 then
        i = i + 3
      else
        i = i + 2
      end
    end
    return table.concat(out)
  end

  --- Frames output as an X4UH-CB sends it: as it is.
  local function telnet(text)
    return text
  end

  C4.CreateTCPClient = function()
    -- `written` holds what the client sent the command line, and `negotiation`
    -- the writes that carried Telnet commands and nothing else. While a read is
    -- handed over, `greetingEnd` is where in it the greeting ends, if it carries it.
    local client = { open = false, written = {}, negotiation = {}, reads = {} }
    table.insert(net.clients, client)
    table.insert(emu.listeners, function(text, alone)
      -- A client in guest mode of its own is a pipe to the port, not a reader
      -- of the command line.
      if client.open and not client.hungUp and not client.guest then
        deliver(client, telnet(text), alone)
      end
    end)
    function client:OnConnect(fn)
      self.onConnect = fn
      return self
    end
    function client:OnRead(fn)
      self.onRead = fn
      return self
    end
    function client:OnDisconnect(fn)
      self.onDisconnect = fn
      return self
    end
    function client:OnError(fn)
      self.onError = fn
      return self
    end
    function client:ReadUpTo() end
    function client:Connect(host, port)
      self.host, self.port = host, port
      if net.silent then
        return self
      end
      C4:SetTimer(net.latencyMs, function()
        if net.refuse then
          if self.onError then
            self.onError(self, -1, "Connection refused")
          end
          return
        end
        self.open = true
        local greeting = nil
        if emu.banner == "prompt" then
          greeting = PROMPT
        elseif emu.banner then
          greeting = TELNET_OPTIONS .. greetingFor(emu:_version())
        end
        if greeting and emu.bannerDelayMs > 0 then
          -- What the client sends meanwhile is read once it has been greeted.
          self.held = {}
          C4:SetTimer(emu.bannerDelayMs, function()
            local held = self.held
            self.held = nil
            if self.open and not self.hungUp then
              deliver(self, greeting, nil, true)
              for _, text in ipairs(held) do
                self:_feed(text)
              end
            end
          end)
        elseif greeting then
          deliver(self, greeting, nil, true)
        end
        if self.onConnect then
          self.onConnect(self)
        end
      end)
      return self
    end
    function client:Write(data)
      local text = unframe(data)
      if text == "" and data ~= "" then
        table.insert(self.negotiation, data)
        return self
      end
      table.insert(self.written, data)
      if self.held then
        table.insert(self.held, text)
      elseif not self.hungUp then
        self:_feed(text)
      end
      return self
    end
    --- Delivers bytes from a port to a client in guest mode of its own.
    function client:hear(text)
      if self.open and not self.hungUp then
        deliver(self, telnet(text))
      end
    end
    function client:_feed(text)
      emu.writer = self
      emu:receive(text)
      emu.writer = nil
    end
    function client:Close()
      self.open = false
      self.guest = nil
    end
    --- Drops the connection from the controller's side.
    function client:drop()
      self.open = false
      self.guest = nil
      if self.onDisconnect then
        self.onDisconnect(self)
      end
    end
    --- Closes the connection from the controller's side once the client has read
    --- what it was sent before.
    function client:hangUp()
      if self.open and not self.hungUp then
        self.hungUp = true
        queue(self, { close = true })
      end
    end
    return client
  end

  --- Connects another client, as a second Telnet user of the controller would.
  --- @return table client The connected client.
  function net.connect()
    return C4:CreateTCPClient():Connect("emulator", 23)
  end

  --- The most recently created open client.
  function net.current()
    for i = #net.clients, 1, -1 do
      if net.clients[i].open then
        return net.clients[i]
      end
    end
    return nil
  end

  function net.restore()
    C4.CreateTCPClient = real
  end

  return net
end

--------------------------------------------------------------------------------
-- Driver boot
--------------------------------------------------------------------------------

Fixtures.DRIVER = HERE .. "/../drivers/orei_tovi/driver.lua"
Fixtures.DRIVER_XML = HERE .. "/../drivers/orei_tovi/driver.xml"
Fixtures.VARIANTS = HERE .. "/../drivers/orei_tovi/variants.json"

--- Fills Properties with every property default declared in driver.xml, the way
--- Director creates them before the driver loads.
--- @param overrides table|nil Property values to use instead of the defaults.
function Fixtures.loadProperties(overrides)
  local file = assert(io.open(Fixtures.DRIVER_XML, "r"))
  local xml = file:read("*a")
  file:close()
  for block in xml:gmatch("<property>(.-)</property>") do
    local name = block:match("<name>(.-)</name>")
    Properties[name] = block:match("<default>(.-)</default>") or ""
  end
  for name, value in pairs(overrides or {}) do
    Properties[name] = value
  end
end

--- Loads the driver and runs it through init against an emulator.
--- @param opts table|nil { properties = {...}, emulator = {...}, network = {...}, connect = bool,
---   avSize = { encoders, decoders } (the driver size; 64x64 by default) }
--- @return table harness { emu, net, Local }
function Fixtures.boot(opts)
  opts = opts or {}
  Local.avSize = opts.avSize or { encoders = 64, decoders = 64 }
  -- The source driver.lua runs both preprocessor arms; the DriverCentral client
  -- is not under test.
  package.loaded["cloud-client-byte"] = true
  Fixtures.loadProperties(opts.properties or { ["IP Address"] = "192.168.6.100" })
  local emu = opts.emu or Fixtures.emulator(opts.emulator)
  local net = Fixtures.network(emu, opts.network)
  dofile(Fixtures.DRIVER)
  OnDriverInit()
  ShimLateInit()
  if opts.connect ~= false then
    -- Connect, sync (300 ms for the greeting, 300 ms of quiet), first poll and details.
    Local.advance(2000)
  end
  return { emu = emu, net = net, Local = Local }
end

--- Loads the DriverCentral build of the driver, with the fake Cloud driver (test/dc_cloud.lua) answering `answer`
--- and `pid` as its product, and lets it connect.
--- @param answer table
--- @param pid integer
--- @return table emu The emulator, whose log holds every line the controller heard.
--- @return table net The network, whose clients are every connection the driver opened.
function Fixtures.bootDriverCentral(answer, pid)
  require("dc_cloud").answer = answer
  Local.avSize = { encoders = 64, decoders = 64 }
  local configInfo = C4.GetDriverConfigInfo
  function C4:GetDriverConfigInfo(section)
    return section == "version" and "20261104" or configInfo(self, section)
  end
  Fixtures.loadProperties({ ["IP Address"] = "192.168.6.100", ["Cloud Status"] = "", ["Automatic Updates"] = "Off" })
  local emu = Fixtures.emulator({
    encoders = { [1] = { name = "Apple TV" }, [2] = { name = "Cable" } },
    decoders = { [1] = { source = 1, name = "Living Room" }, [2] = { name = "Kitchen" } },
  })
  local net = Fixtures.network(emu)
  require("lib.drivercentral").PRODUCT_ID = pid
  require("c4_fixtures").dofileBuild(Fixtures.DRIVER, "drivercentral")
  OnDriverInit()
  ShimLateInit()
  Local.advance(3000)
  return emu, net
end

--- Removes the driver as deleting it from the project does, so the next boot is
--- a newly added driver: its storage, variables, bindings, timers, and modules
--- are gone. The emulator is kept.
--- @param h table The harness Fixtures.boot returned.
function Fixtures.remove(h)
  OnDriverDestroyed()
  Local.clearTimers()
  ShimPersistLand()
  for _, key in ipairs({
    "Values",
    "Events",
    "Conditionals",
    "ConnectionBindings",
    "Endpoints",
    "RoutingPresets",
    "Announcements",
    "Announced",
  }) do
    C4:PersistDeleteValue(key)
  end
  ShimRestartDirector()
  ShimResetDynamicBindings()
  ShimResetEvents()
  for name in pairs(package.loaded) do
    if name:match("^lib%.") or name:match("^tovi%.") or name == "constants" then
      package.loaded[name] = nil
    end
  end
  h.net.restore()
  Local.resetRecords()
  Local.routes = {}
end

--- Finds one of the driver's dynamic bindings by display name.
--- @param name string The display name, e.g. "Decoder 1 IR".
--- @return integer|nil bindingId The binding id.
function Fixtures.bindingId(name)
  for id, binding in pairs(ShimDynamicBindings()) do
    if binding.name == name then
      return id
    end
  end
  return nil
end

--------------------------------------------------------------------------------
-- Programming
--------------------------------------------------------------------------------

--- One of the driver's dynamic conditionals, as Composer reads it.
--- @param statement string Its condition statement, e.g. "Endpoint is online".
--- @return table|nil conditional The conditional.
function Fixtures.conditional(statement)
  for _, conditional in pairs(GetConditionals()) do
    if conditional.condition_statement == statement then
      return conditional
    end
  end
  return nil
end

--- The items of a dynamic LIST conditional's list.
--- @param statement string Its condition statement.
--- @return string[] items The items, in order.
function Fixtures.listItems(statement)
  local items = {}
  local conditional = Fixtures.conditional(statement)
  for item in tostring(conditional and conditional.list_items or ""):gmatch("[^,]+") do
    items[#items + 1] = item
  end
  return items
end

--- Tests a conditional the way Director does.
--- @param name string A static conditional's name (driver.xml), or a dynamic one's condition statement.
--- @param value string The VALUE chosen in programming.
--- @param logic string|nil The LOGIC, "EQUAL" by default.
--- @return any result What the driver answered.
function Fixtures.test(name, value, logic)
  local conditional = Fixtures.conditional(name)
  return TestCondition(conditional and conditional.name or name, { VALUE = value, LOGIC = logic or "EQUAL" })
end

--- What programming reads when each event fires, recorded as it fires: the
--- endpoint "Event endpoint is" holds for, the value the signal and display
--- conditionals hold for, whether "Endpoint is online" holds for the event
--- endpoint, and the Offline Endpoints variable.
--- @type { event: string, at: integer, endpoint: string|nil, signal: string|nil, display: string|nil, online: boolean|nil, offline: string|nil }[]
Fixtures.fires = {}

--- The endpoint "Event endpoint is" holds right now, as "Decoder 3".
--- @return string|nil endpoint The endpoint, or nil if it holds for none.
function Fixtures.eventEndpoint()
  for _, kind in ipairs({ "Encoder", "Decoder" }) do
    for id = 1, 128 do
      local label = kind .. " " .. id
      if Fixtures.test("Event endpoint", label) == true then
        return label
      end
    end
  end
  return nil
end

--- Which of a BOOL conditional's two values holds right now.
--- @param name string The conditional's name.
--- @param trueText string Its true_text.
--- @param falseText string Its false_text.
--- @return string|nil value The value that holds, or nil if neither does.
local function boolValue(name, trueText, falseText)
  if Fixtures.test(name, trueText) == true then
    return trueText
  elseif Fixtures.test(name, falseText) == true then
    return falseText
  end
  return nil
end

local realFireEvent = C4.FireEvent
function C4:FireEvent(name)
  local endpoint = Fixtures.eventEndpoint()
  local online = nil
  if endpoint then
    online = Fixtures.test("Endpoint is online", endpoint)
  end
  table.insert(Fixtures.fires, {
    event = name,
    at = Local.now(),
    endpoint = endpoint,
    signal = boolValue("EVENT_ENDPOINT_SIGNAL", "Present", "Absent"),
    display = boolValue("EVENT_ENDPOINT_DISPLAY", "Connected", "Disconnected"),
    online = online,
    offline = Variables["Offline Endpoints"],
  })
  return realFireEvent(self, name)
end

--- Forgets the recorded fires.
function Fixtures.clearFires()
  Fixtures.fires = {}
end

--- The recorded fires of one event, as "Decoder 3" (with the state, for the
--- signal and display events: "Encoder 1 Absent").
--- @param event string The event name.
--- @return string[] fires The fires, in order.
function Fixtures.firesOf(event)
  local list = {}
  for _, fire in ipairs(Fixtures.fires) do
    if fire.event == event then
      local text = tostring(fire.endpoint)
      if event == "Encoder Signal Changed" then
        text = text .. " " .. tostring(fire.signal)
      elseif event == "Decoder Display Changed" then
        text = text .. " " .. tostring(fire.display)
      end
      list[#list + 1] = text
    end
  end
  return list
end

--- The Print Endpoint Report line for one endpoint.
--- @param label string "Decoder 3".
--- @return string|nil line The line.
function Fixtures.reportLine(label)
  local _, _, report = require("testlib").capture(function()
    ExecuteCommand("Print Endpoint Report", {})
  end)
  return report:match("%s(" .. label .. "[ -][^\n]*)")
end

Fixtures.Local = Local

return Fixtures
