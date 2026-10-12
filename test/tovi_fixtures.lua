-- A ToVi controller (X4UH-CB) emulator for driver tests, plus a fake Control4 TCP
-- client wired to it.
--
-- The emulator answers the TOV command line the way the FW 1.10.03 API reference
-- documents it: CR-terminated commands, [SUCCESS]/[ERROR] lines, status blocks
-- with the firmware's column padding, a prompt with no newline after it, silent
-- GUEST entry, and the RESET confirmation question. It keeps routing and health
-- state, so a route the driver makes shows up in the next TOV GET STATUS.
--
-- It has ONE command line however many clients connect: every client's input
-- feeds the same parser, every client sees all of its output, and guest mode
-- belongs to the command line, not to the client that asked for it. While it
-- lasts, whatever any client sends goes out of the endpoint's RS-232 port, and
-- closing a connection does not end it; only EXITGUEST does. That is the model
-- that reproduces a log from a real X4UH-CB line for line. The API reference does
-- not describe it, so what the model has to guess is an option: where guest mode
-- looks for EXITGUEST (`exitMatch`), what the firmware does with EXITGUEST at a
-- normal prompt (`exitAtPrompt`, where "close" is what a real one did to a driver
-- that sent it on connect: hang up) and in guest mode (`exitInGuest`), whether a
-- bare CR earns a prompt (`answerBlank`) and what is printed in front of it
-- (`blankPrefix`), whether it executes anything at all (`executes`), and how long
-- it takes to answer (`answerDelayMs`, `statusDelayMs`).
--
-- test/emulator/tovi_emulator.py serves the same command line over real Telnet
-- for testing against a live Control4 controller. Its --exit-closes and
-- --no-cr-prompt flags are `exitAtPrompt = "close"` and `answerBlank = false`;
-- every other option is at its default there.

local Local = require("c4_local")

local Fixtures = {}

local PROMPT = "X4UH-CB> "
local RULE = string.rep("=", 64)
local SIGNAL_FIELDS = { VIDEO = "video", AUDIO = "audio", IR = "ir", RS232 = "serial", USB = "usb", CEC = "cec" }
local SIGNAL_WORDS = { VIDEO = "video", AUDIO = "audio", IR = "ir", RS232 = "serial", USB = "usb", CEC = "cec" }
local BAUD_RATES = { 300, 600, 1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200 }

--- Pads every IPv4 octet to three digits, as the controller prints them.
local function padIp(ip)
  return (ip:gsub("%d+", function(octet)
    return string.format("%03d", tonumber(octet))
  end))
end

local function onOff(value)
  return value and "On" or "Off"
end

--------------------------------------------------------------------------------
-- Emulator
--------------------------------------------------------------------------------

local Emulator = {}
Emulator.__index = Emulator

--- Creates an emulator.
--- @param opts table|nil { encoders = { [id] = {...} }, decoders = { [id] = {...} }, banner = bool, echo = bool,
---   exitMatch = "anywhere" | "write" | "line" | "never",
---   exitAtPrompt = "success" | "error" | "silent" | "close", exitInGuest = "success" | "close" | "refuse",
---   answerBlank = bool, blankPrefix = string, executes = bool, answerDelayMs = integer, statusDelayMs = integer }
function Fixtures.emulator(opts)
  opts = opts or {}
  local emu = setmetatable({}, Emulator)
  emu.banner = opts.banner ~= false
  emu.echo = opts.echo == true
  emu.firmware = "1.10.03(L)"
  emu.encoders = {}
  emu.decoders = {}
  emu.log = {}
  emu.irSends = {}
  emu.serialSends = {}
  emu.cecSends = {}
  emu.guestConfig = {}
  emu.unresponsive = false
  -- The one command line: its unparsed input, its state, and who hears its output.
  emu.input = ""
  emu.console = {}
  emu.listeners = {}
  -- Where guest mode looks for EXITGUEST: anywhere in what it receives, only at
  -- the start of a write, only as a whole CR-terminated line, or never.
  emu.exitMatch = opts.exitMatch or "anywhere"
  -- What EXITGUEST gets at a normal prompt: the documented [SUCCESS], the
  -- [ERROR] any unknown word gets, only a prompt, or the sender's connection closed.
  emu.exitAtPrompt = opts.exitAtPrompt or "success"
  -- What EXITGUEST gets in guest mode: guest mode left with the documented
  -- [SUCCESS], left with the sender's connection closed, or not left and the
  -- sender's connection closed ("refuse").
  emu.exitInGuest = opts.exitInGuest or "success"
  -- Whether an empty line earns a prompt, and what is printed in front of it
  -- (a command line usually starts a new line first: "\r\n").
  emu.answerBlank = opts.answerBlank ~= false
  emu.blankPrefix = opts.blankPrefix or ""
  -- False for a command line that prints a prompt for an empty line and does
  -- nothing with anything else.
  emu.executes = opts.executes ~= false
  emu.answerDelayMs = opts.answerDelayMs or 0
  -- How long TOV GET STATUS takes, when that differs from everything else.
  emu.statusDelayMs = opts.statusDelayMs
  for id, e in pairs(opts.encoders or { [1] = {}, [2] = {} }) do
    emu.encoders[id] = {
      type = e.type or "X4UH-UC-ETX",
      online = e.online ~= false,
      signal = e.signal ~= false,
      name = e.name or string.format("TX%d", id),
      version = "1.10.02",
      ip = string.format("169.254.10.%d", id),
      mac = string.format("6C:DF:FB:00:10:%02X", id),
      audioInput = "HDMI",
    }
  end
  for id, d in pairs(opts.decoders or { [1] = {}, [2] = {} }) do
    local source = d.source or 0
    emu.decoders[id] = {
      type = d.type or "X4UH-KVM-ERX",
      online = d.online ~= false,
      hdmi = d.hdmi ~= false,
      name = d.name or string.format("RX%d", id),
      version = "1.10.02",
      ip = string.format("169.254.20.%d", id),
      mac = string.format("6C:DF:FB:00:20:%02X", id),
      mode = d.mode or "MX",
      resolution = 0,
      output = true,
      mute = false,
      routes = { video = source, audio = source, ir = source, serial = source, usb = source, cec = source },
    }
  end
  return emu
end

--- The TOV GET STATUS block.
function Emulator:statusBlock()
  local lines = {
    RULE,
    "              X4UH-CB Status Info",
    "              FW Version: " .. self.firmware,
    "",
    "Power\tIR\tBaud",
    "On \tOn \t57600 ",
    "",
    "ENC     Type            EDID    IP               NET/Sig",
  }
  local ids = {}
  for id in pairs(self.encoders) do
    ids[#ids + 1] = id
  end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local e = self.encoders[id]
    lines[#lines + 1] =
      string.format("%03d     %-16sDF000   %-17s%s /%s", id, e.type, padIp(e.ip), onOff(e.online), onOff(e.signal))
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "DEC     Type            From    IP               NET/HDMI  Res  Mode"
  ids = {}
  for id in pairs(self.decoders) do
    ids[#ids + 1] = id
  end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local d = self.decoders[id]
    local pair = string.format("%s /%s", onOff(d.online), onOff(d.hdmi))
    lines[#lines + 1] = string.format(
      "%03d     %-16s%03d     %-17s%-10s%02d   %s",
      id,
      d.type,
      d.routes.video,
      padIp(d.ip),
      pair,
      d.resolution,
      d.mode
    )
  end
  for _, line in ipairs({
    "",
    "LAN     DHCP    IP              Gateway         SubnetMask",
    "01_POE  Off     169.254.008.100 169.254.008.001 255.255.000.000",
    "02_CTRL On      192.168.006.100 192.168.006.001 255.255.255.000",
    "        (static:192.168.006.100 192.168.006.001 255.255.255.000)",
    "",
    "Telnet  SSH     HTTPS   LAN01 MAC           LAN02 MAC",
    "0023    Off     Off     6C:DF:FB:00:CD:C6   6C:DF:FB:00:CD:F8",
    "",
    "Domain Name",
    "controller.local",
    RULE,
    "",
  }) do
    lines[#lines + 1] = line
  end
  return table.concat(lines, "\r\n")
end

--- The TOV GET DEC|ENC n STATUS block.
function Emulator:detailBlock(kind, id)
  if kind == "ENC" then
    local e = self.encoders[id]
    return table.concat({
      RULE,
      "              X4UH-CB Encoder Info",
      "              FW Version: 1.10.03",
      "",
      "ID    Type            Net    Sig   Ver      EDID   Aud   MCast   Name",
      string.format(
        "%03d   %-16s%-7s%-6s%-9sDF000  %-6sOn      %s",
        id,
        e.type,
        onOff(e.online),
        onOff(e.signal),
        e.version,
        e.audioInput,
        e.name
      ),
      "    >>Fix    Arc ",
      "             000 ",
      "    >>Sel    Arc ",
      "             000 ",
      "    >>SAC    SGEn/Br/Bit",
      "      ARC    Off /9 /8n1",
      "    >>IM     MAC",
      "      Static " .. e.mac,
      "    >>IP               GW               SM",
      "      " .. padIp(e.ip) .. "  169.254.001.001  255.255.000.000",
      RULE,
      "",
    }, "\r\n")
  end
  local d = self.decoders[id]
  local r = d.routes
  return table.concat({
    RULE,
    "              X4UH-CB Decoder Info",
    "              FW Version: 1.10.03",
    "",
    "ID    Type            Net    HPD   Ver      Mode   Res   Rotate  Name",
    string.format(
      "%03d   %-16s%-7s%-6s%-9s%-7s%02d    0       %s",
      id,
      d.type,
      onOff(d.online),
      onOff(d.hdmi),
      d.version,
      d.mode,
      d.resolution,
      d.name
    ),
    "    >>Fix    Vid /Aud /IR  /Ser /USB /CEC   MCast Video Mute",
    string.format("             000 /000 /000 /000 /000 /000   On    %-6s%s", onOff(d.output), onOff(d.mute)),
    "    >>Sel    Vid /Aud /IR  /Ser /USB /CEC ",
    string.format("             %03d /%03d /%03d /%03d /%03d /%03d ", r.video, r.audio, r.ir, r.serial, r.usb, r.cec),
    "    >>SAC    OSP   SGEn/Br/Bit",
    "      ARC    4     Off /9 /8n1",
    "    >>IM     MAC",
    "      Static " .. d.mac,
    "    >>IP               GW               SM",
    "      " .. padIp(d.ip) .. "  169.254.001.001  255.255.000.000",
    RULE,
    "",
  }, "\r\n")
end

--- Sends command-line output to every client.
--- @param text string The output.
function Emulator:emit(text)
  for _, listener in ipairs(self.listeners) do
    listener(text)
  end
end

--- Finds EXITGUEST in bytes received in guest mode, by the rule in `exitMatch`.
--- @param data string One write's bytes.
--- @return string forwarded The bytes that go out of the port.
--- @return string|nil rest What followed the token, or nil when guest mode goes on.
function Emulator:_scanGuest(data)
  local match = self.exitMatch
  if match == "anywhere" then
    local start, finish = data:find("EXITGUEST", 1, true)
    if start then
      return data:sub(1, start - 1), data:sub(finish + 1)
    end
  elseif match == "write" then
    if data:sub(1, 9) == "EXITGUEST" then
      return "", data:sub(10)
    end
  elseif match == "line" then
    -- Line buffered: a line goes out of the port when its CR arrives.
    self.guestLine = (self.guestLine or "") .. data
    local forwarded = {}
    while true do
      local line, rest = self.guestLine:match("^(.-)\r(.*)$")
      if not line then
        return table.concat(forwarded), nil
      end
      self.guestLine = rest
      if line == "EXITGUEST" then
        self.guestLine = nil
        return table.concat(forwarded), rest
      end
      forwarded[#forwarded + 1] = line .. "\r"
    end
  end
  return data, nil
end

--- Feeds bytes from any client to the command line. In guest mode they go out of
--- the endpoint's RS-232 port instead, up to the EXITGUEST token.
--- @param data string One write's bytes.
function Emulator:receive(data)
  while data ~= "" do
    local guest = self.console.guest
    if guest then
      if self.unresponsive then
        return
      end
      local forwarded, rest = self:_scanGuest(data)
      if forwarded ~= "" then
        table.insert(self.serialSends, { kind = guest.kind, id = guest.id, data = forwarded, guest = true })
      end
      if not rest then
        return
      end
      if self.exitInGuest == "refuse" then
        self:_hangUp()
        return
      end
      self.console.guest = nil
      if self.exitInGuest == "close" then
        self:_hangUp()
        return
      end
      self:_answer("[SUCCESS]Exit guest.\r\n" .. PROMPT)
      data = rest
    else
      self.input = self.input .. data
      data = ""
      while true do
        local line, rest = self.input:match("^(.-)\r\n?(.*)$")
        if not line then
          break
        end
        self.input = rest
        if not self.unresponsive then
          local response = self:handle(line, self.console)
          if response ~= nil then
            local echo = self.echo and (line .. "\r\n") or ""
            local body = response ~= "" and (response .. "\r\n") or self.blankPrefix
            local isStatus = line:upper():match("^%s*TOV GET STATUS") ~= nil
            self:_answer(echo .. body .. PROMPT, isStatus and self.statusDelayMs or nil)
          end
        end
        if self.console.guest then
          -- Whatever followed the guest command is for the port.
          data, self.input = self.input, ""
          break
        end
      end
    end
  end
end

--- Closes the connection of the client whose bytes are being handled.
function Emulator:_hangUp()
  local writer = self.writer
  if writer then
    C4:SetTimer(1, function()
      if writer.open then
        writer:drop()
      end
    end)
  end
end

--- Emits an answer, `answerDelayMs` late when that is set.
--- @param text string The answer.
--- @param delayMs integer|nil A delay to use instead.
function Emulator:_answer(text, delayMs)
  delayMs = delayMs or self.answerDelayMs
  if delayMs > 0 then
    C4:SetTimer(delayMs, function()
      self:emit(text)
    end)
  else
    self:emit(text)
  end
end

--- Handles one command line.
--- @param line string The command, without CR.
--- @param conn table The command line's state (guest mode, a pending RESET question).
--- @return string|nil response The reply text before the prompt, or nil for no reply at all.
function Emulator:handle(line, conn)
  table.insert(self.log, line)
  local upper = line:upper():gsub("^%s+", ""):gsub("%s+$", "")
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
    return "[ERROR]Error answer, RESET process ignored."
  end
  if upper == "EXITGUEST" then
    if self.exitAtPrompt == "close" then
      self:_hangUp()
      return nil
    end
    if self.exitAtPrompt == "silent" then
      return ""
    end
    return self.exitAtPrompt == "error" and "[ERROR]Command not found." or "[SUCCESS]Exit guest."
  end
  if upper:match("^TOV SET RESET") then
    conn.pendingReset = true
    return 'Sure to RESET system to default settings? Type "Yes" after next prompt to confirm...'
  end
  if upper:match("^TOV GET STATUS") then
    return self:statusBlock()
  end
  local kind, id, rest = upper:match("^TOV GET (%u%u%u) (%d+) STATUS")
  if kind then
    id = tonumber(id)
    local table_ = kind == "ENC" and self.encoders or self.decoders
    if not table_[id] then
      return string.format("[ERROR]%s %03d does not exist.", kind == "ENC" and "Encoder" or "Decoder", id)
    end
    return self:detailBlock(kind, id)
  end
  local setKind, setId, args = upper:match("^TOV SET (%u%u%u) (%d+) (.*)$")
  if setKind == "DEC" or setKind == "ENC" then
    setId = tonumber(setId)
    local endpoints = setKind == "ENC" and self.encoders or self.decoders
    local noun = setKind == "ENC" and "encoder" or "decoder"
    local targets = {}
    if setId == 0 then
      for targetId in pairs(endpoints) do
        targets[#targets + 1] = targetId
      end
    elseif endpoints[setId] then
      targets[1] = setId
    else
      return string.format("[ERROR]%s %03d does not exist.", noun:gsub("^%l", string.upper), setId)
    end
    local function offline()
      for _, targetId in ipairs(targets) do
        if not endpoints[targetId].online then
          return string.format("[ERROR]%s %03d is offline.", noun:gsub("^%l", string.upper), targetId)
        end
      end
    end
    local encoder, signal = args:match("^SWITCH (%d+) (%u+%d*)$")
    if setKind == "DEC" and encoder then
      encoder = tonumber(encoder)
      if signal ~= "ALL" and not SIGNAL_FIELDS[signal] then
        return '[ERROR]DEC unknow param. Type "HELP" for more reference.'
      end
      for _, targetId in ipairs(targets) do
        local routes = self.decoders[targetId].routes
        if signal == "ALL" then
          for _, field in pairs(SIGNAL_FIELDS) do
            routes[field] = encoder
          end
        else
          routes[SIGNAL_FIELDS[signal]] = encoder
        end
      end
      local word = signal == "ALL" and "" or (SIGNAL_WORDS[signal] .. " ")
      return string.format("[SUCCESS]Set decoder %03d %sfrom encoder %03d.", setId, word, encoder)
    end
    local outputState = args:match("^OUTPUT (ON)$") or args:match("^OUTPUT (OFF)$")
    if setKind == "DEC" and outputState then
      for _, targetId in ipairs(targets) do
        self.decoders[targetId].output = outputState == "ON"
      end
      return string.format("[SUCCESS]Set decoder %03d output %s.", setId, outputState:lower())
    end
    local muteState = args:match("^OUTPUT MUTE (%u+)$")
    if setKind == "DEC" and muteState then
      for _, targetId in ipairs(targets) do
        self.decoders[targetId].mute = muteState == "ON"
      end
      return string.format("[SUCCESS]Set decoder %03d output mute %s.", setId, muteState:lower())
    end
    local mode = args:match("^MODE (%u%u)$")
    if setKind == "DEC" and mode then
      self.decoders[setId].mode = mode
      return string.format("[SUCCESS]Set decoder %03d to %s mode.", setId, mode == "VW" and "video wall" or "matrix")
    end
    local words = args:match("^IR SEND (.+)$")
    if words then
      local err = offline()
      if err then
        return err
      end
      table.insert(self.irSends, { kind = setKind, id = setId, words = words })
      return string.format("[SUCCESS]Send IR data to %s %03d done.", noun, setId)
    end
    local hex = args:match("^SENDGUEST HEX (.+)$")
    if hex then
      local bytes = hex:gsub("%s", ""):gsub("%x%x", function(byte)
        return string.char(tonumber(byte, 16))
      end)
      table.insert(self.serialSends, { kind = setKind, id = setId, data = bytes })
      return string.format("[SUCCESS]Set %s %03d serial guest message success.", noun, setId)
    end
    local cec = args:match("^CEC SEND (.+)$")
    if cec then
      table.insert(self.cecSends, { kind = setKind, id = setId, bytes = cec })
      return string.format("[SUCCESS]Send CEC data to %s %03d done.", noun, setId)
    end
    local baud, bits = args:match("^GUEST ON BR (%d) BIT (%w+)$")
    if baud then
      self.guestConfig[setKind .. ":" .. setId] = { baud = BAUD_RATES[tonumber(baud) + 1], bits = bits:lower() }
      return "[SUCCESS]Set serial guest mode config done."
    end
    if args == "GUEST" then
      local err = offline()
      if err then
        return err
      end
      conn.guest = { kind = setKind, id = setId }
      return nil
    end
    if args == "REBOOT" then
      return string.format("[SUCCESS]Set %s %03d reboot and apply all the new config.", noun, setId)
    end
    if args == "LED ON 90" then
      return string.format(
        "[SUCCESS]Set %s %03d LED 90 seconds auto off.",
        setKind == "ENC" and "input" or "output",
        setId
      )
    end
    if args:match("^RELAY %d %u+$") or args:match("^IO %d OUT %d$") or args:match("^OUTPUT OSD") then
      return "[SUCCESS]Done."
    end
    return string.format('[ERROR]%s unknow param. Type "HELP" for more reference.', setKind)
  end
  if upper:match("^TOV SET GPIO") or upper:match("^TOV APPLY WALL") then
    return "[SUCCESS]Done."
  end
  return "[ERROR]Command not found."
end

--- Sets an endpoint's reachability.
function Emulator:setOnline(kind, id, online)
  local endpoint = (kind == "ENC" and self.encoders or self.decoders)[id]
  endpoint.online = online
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
--- @return table net { clients = {...}, restore = fn, refuse = bool, separateReads = bool, connect = fn }
function Fixtures.network(emu, opts)
  opts = opts or {}
  local net = {
    clients = {},
    refuse = opts.refuse == true,
    latencyMs = opts.latencyMs or 5,
    separateReads = opts.separateReads == true,
  }
  local real = C4.CreateTCPClient

  -- Like a real socket, everything sent within one latency window arrives as one
  -- read, so a reply and the prompt after the next one can share a line.
  local function deliver(client, text)
    if net.separateReads then
      -- Each thing the controller prints arrives as a read of its own.
      C4:SetTimer(net.latencyMs, function()
        if client.open and client.onRead then
          client.onRead(client, text)
        end
      end)
      return
    end
    if client.pending then
      client.pending = client.pending .. text
      return
    end
    client.pending = text
    C4:SetTimer(net.latencyMs, function()
      local pending = client.pending
      client.pending = nil
      if client.open and client.onRead and pending then
        client.onRead(client, pending)
      end
    end)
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

  C4.CreateTCPClient = function()
    local client = { open = false, written = {} }
    table.insert(net.clients, client)
    table.insert(emu.listeners, function(text)
      if client.open then
        deliver(client, text)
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
      C4:SetTimer(net.latencyMs, function()
        if net.refuse then
          if self.onError then
            self.onError(self, -1, "Connection refused")
          end
          return
        end
        self.open = true
        if emu.banner then
          deliver(self, "\r\nWelcome to X4UH-CB\r\n" .. PROMPT)
        end
        if self.onConnect then
          self.onConnect(self)
        end
      end)
      return self
    end
    function client:Write(data)
      table.insert(self.written, data)
      emu.writer = self
      emu:receive(unframe(data))
      emu.writer = nil
      return self
    end
    function client:Close()
      self.open = false
    end
    --- Drops the connection from the controller's side.
    function client:drop()
      self.open = false
      if self.onDisconnect then
        self.onDisconnect(self)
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

local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "."

Fixtures.DRIVER = HERE .. "/../drivers/orei_tovi/driver.lua"
Fixtures.DRIVER_XML = HERE .. "/../drivers/orei_tovi/driver.xml"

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
  OnDriverLateInit()
  if opts.connect ~= false then
    -- Connect, sync (300 ms for the greeting, 300 ms of quiet), first poll and details.
    Local.advance(2000)
  end
  return { emu = emu, net = net, Local = Local }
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

Fixtures.Local = Local

return Fixtures
