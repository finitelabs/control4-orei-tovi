-- Pins the ToVi CLI parsers and command builders to the literal responses in the
-- vendor API reference (FW 1.10.03), and to the blocks an X4UH-CB on that firmware
-- printed (fixtures/hardware: each the bytes a controller sent, with addresses and
-- names replaced). The status blocks pad their columns with runs of spaces and a
-- tab, and end two of their lines in a bare LF, so parsing must not depend on
-- exact spacing; the fixtures are byte-exact copies.
-- Also pins how received output is split at its prompts, how the echo of a typed
-- line is told from other output, and how the controller's greeting is known.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_protocol.lua)

local T = require("testlib")

local Protocol = require("tovi.protocol")

local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "."

--- Reads a fixture as a list of lines, the shape a session hands to the parsers.
local function fixture(name)
  local file = assert(io.open(HERE .. "/fixtures/" .. name, "r"))
  local text = file:read("*a")
  file:close()
  local lines = {}
  for line in (text .. "\n"):gmatch("(.-)\r?\n") do
    lines[#lines + 1] = line
  end
  return lines
end

--- Splits what a controller sent into lines as a session does: CR LF, a bare CR
--- and a bare LF each end one.
local function received(text)
  local lines = {}
  for line in (text:gsub("\r\n", "\n"):gsub("\r", "\n") .. "\n"):gmatch("(.-)\n") do
    lines[#lines + 1] = line
  end
  return lines
end

--- Reads a block a controller printed, as the lines a session hands to the parsers.
local function hardware(name)
  local file = assert(io.open(HERE .. "/fixtures/hardware/" .. name, "rb"))
  local text = file:read("*a")
  file:close()
  return received(text)
end

--- The six sources of a decoder's >>Fix or >>Sel row.
local function sources(video, audio, ir, serial, usb, cec)
  return { video = video, audio = audio, ir = ir, serial = serial, usb = usb, cec = cec }
end

local PIN = { ioVoltage = 12, ioDirection = "Out", ioLevel = 0, relay = "Open" }

T.section("TOV GET STATUS")
do
  local status = Protocol.parseStatus(fixture("get_status.txt"))
  T.truthy("parses", status)
  --- @cast status -nil
  T.eq("firmware", status.firmware, "1.10.03(L)")
  T.eq("power and IR", { status.power, status.ir }, { "On", "On" })
  T.eq("baud", status.baud, 57600)
  T.eq("encoder ids", { status.encoders[2] ~= nil, status.encoders[4] ~= nil, status.encoders[3] }, { true, true })
  T.eq("encoder 2", status.encoders[2], {
    id = 2,
    type = "X4UH-UC-ETX",
    edid = "DF000",
    ip = "169.254.10.2",
    online = true,
    signal = false,
  })
  T.eq("decoder 3", status.decoders[3], {
    id = 3,
    type = "X4UH-KVM-ERX",
    source = 1,
    ip = "169.254.20.3",
    online = true,
    hdmi = true,
    resolution = 0,
    mode = "MX",
  })
  T.eq("decoder 5 hdmi off", status.decoders[5].hdmi, false)
  T.eq("control lan", status.lan["02_CTRL"], {
    dhcp = true,
    ip = "192.168.6.100",
    gateway = "192.168.6.1",
    mask = "255.255.255.0",
    loading = false,
    static = { ip = "192.168.6.100", gateway = "192.168.6.1", mask = "255.255.255.0" },
  })
  T.eq("video lan, which has no static line under it", status.lan["01_POE"], {
    dhcp = false,
    ip = "169.254.8.100",
    gateway = "169.254.8.1",
    mask = "255.255.0.0",
    loading = false,
  })
  T.eq("telnet port", status.telnetPort, 23)
  T.eq("SSH and HTTPS", { status.ssh, status.https }, { "Off", "Off" })
  T.eq("macs", status.macs, { "6C:DF:FB:00:CD:C6", "6C:DF:FB:00:CD:F8" })
  T.eq("hostname", status.hostname, "controller.local")
end

T.section("TOV GET STATUS tolerates the unknown")
do
  local status = Protocol.parseStatus({
    "ENC     Type            EDID    IP               NET/Sig",
    "007     X4UH-UC-ETX     DF000   169.254.010.007  Off /Off",
    "DEC     Type            From    IP               NET/HDMI  Res  Mode",
    "009     X4UH-KVM-ERX    000     169.254.020.009  Off/Off   02   VW",
    "LAN     DHCP    IP              Gateway         SubnetMask",
    "01_POE  On      Loading...",
  })
  --- @cast status -nil
  T.eq("offline encoder", status.encoders[7].online, false)
  T.eq("decoder with no source", status.decoders[9].source, 0)
  T.eq("decoder resolution and mode", { status.decoders[9].resolution, status.decoders[9].mode }, { 2, "VW" })
  T.eq("lan loading", status.lan["01_POE"].loading, true)
  T.eq("not a status block", Protocol.parseStatus({ "[SUCCESS]Set decoder 001 video from encoder 001." }), nil)
  T.eq("empty tables still parse", Protocol.parseStatus({ "ENC     Type", "DEC     Type" }) ~= nil, true)
end

T.section("TOV GET ENC n STATUS")
do
  local details = Protocol.parseEndpointStatus(Protocol.Kind.ENCODER, fixture("get_enc_002_status.txt"))
  local enc = details[2]
  T.truthy("encoder 2 parsed", enc)
  T.eq("main row", {
    enc.type,
    enc.online,
    enc.signal,
    enc.version,
    enc.edid,
    enc.audioInput,
    enc.multicast,
  }, {
    "X4UH-UC-ETX",
    true,
    false,
    "1.10.02",
    "DF000",
    "HDMI",
    true,
  })
  T.eq("name keeps its space", enc.name, "TX4-1660 IN0058")
  T.eq("arc", { enc.fixedArc, enc.selectedArc }, { 0, 0 })
  T.eq("sac and guest", { enc.sac, enc.guestEnabled, enc.guestBaud, enc.guestBits }, { "ARC", false, 115200, "8n1" })
  T.eq("pin 1", enc.pins[1], { ioVoltage = 12, ioDirection = "Out", ioLevel = 0, relay = "Open" })
  T.eq("pin 2", enc.pins[2], { ioVoltage = 12, ioDirection = "Out", ioLevel = 0, relay = "Open" })
  T.eq("ir voltage and phy", { enc.irVoltage, enc.phy }, { 12, "Copper" })
  T.eq("mac", enc.mac, "6C:DF:FB:05:96:54")
  T.eq("ip, gateway and mask", { enc.ip, enc.gateway, enc.mask }, { "169.254.10.2", "169.254.1.1", "255.255.0.0" })
end

T.section("TOV GET DEC n STATUS")
do
  local details = Protocol.parseEndpointStatus(Protocol.Kind.DECODER, fixture("get_dec_003_status.txt"))
  local dec = details[3]
  T.truthy("decoder 3 parsed", dec)
  T.eq("main row", { dec.type, dec.online, dec.hpd, dec.version, dec.mode, dec.resolution, dec.rotate }, {
    "X4UH-KVM-ERX",
    true,
    true,
    "1.10.02",
    "MX",
    0,
    0,
  })
  T.eq("name", dec.name, "RX3-IN0058")
  T.eq("fixed routes", dec.fixed, { video = 0, audio = 0, ir = 0, serial = 0, usb = 0, cec = 0 })
  T.eq("selected routes", dec.selected, { video = 1, audio = 1, ir = 1, serial = 1, usb = 1, cec = 1 })
  T.eq("output state", { dec.multicast, dec.videoOutput, dec.muted }, { true, true, false })
  T.eq("sac and guest", { dec.sac, dec.guestEnabled, dec.guestBaud, dec.guestBits }, { "ARC", false, 115200, "8n1" })
  T.eq("osp", dec.osp, 4)
  T.eq("mac", dec.mac, "6C:DF:FB:09:80:B5")
end

T.section("TOV GET STATUS as a controller printed it")
do
  local status = Protocol.parseStatus(hardware("get_status.txt"))
  T.truthy("parses", status)
  --- @cast status -nil
  T.eq("firmware", status.firmware, "1.10.03(L)")
  T.eq("power, IR and baud", { status.power, status.ir, status.baud }, { "On", "On", 57600 })
  local function encoder(id, host, signal)
    return {
      id = id,
      type = "X4UH-KVM-ETX",
      edid = "DF020",
      ip = "192.168.20." .. host,
      online = true,
      signal = signal,
    }
  end
  T.eq("every encoder", status.encoders, {
    encoder(1, 23, true),
    encoder(2, 32, true),
    encoder(3, 115, false),
  })
  local function decoder(id, host, source, hdmi)
    return {
      id = id,
      type = "X4UH-KVM-ERX",
      source = source,
      ip = "192.168.20." .. host,
      online = true,
      hdmi = hdmi,
      resolution = 0,
      mode = "MX",
    }
  end
  T.eq("every decoder and its route", status.decoders, {
    decoder(1, 172, 1, false),
    decoder(2, 175, 0, true),
    decoder(3, 176, 2, true),
  })
  T.eq("both LAN rows, each with the static line under it", status.lan, {
    ["01_POE"] = {
      dhcp = true,
      ip = "192.168.20.31",
      gateway = "192.168.20.1",
      mask = "255.255.255.0",
      loading = false,
      static = { ip = "192.168.20.2", gateway = "192.168.20.1", mask = "255.255.255.0" },
    },
    ["02_CTRL"] = {
      dhcp = true,
      ip = "192.168.10.20",
      gateway = "192.168.10.1",
      mask = "255.255.255.0",
      loading = false,
      static = { ip = "192.168.6.100", gateway = "192.168.6.1", mask = "255.255.255.0" },
    },
  })
  T.eq("Telnet, SSH and HTTPS", { status.telnetPort, status.ssh, status.https }, { 23, "Off", "Off" })
  T.eq("macs", status.macs, { "6C:DF:FB:00:00:01", "6C:DF:FB:00:00:02" })
  T.eq("hostname", status.hostname, "controller-00001.local")
  T.eq("which is no error", Protocol.responseError(hardware("get_status.txt")), nil)
end

T.section("TOV GET ENC n STATUS as a controller printed it")
do
  local function encoder(id, name, host, mac, signal, sac)
    return {
      id = id,
      type = "X4UH-KVM-ETX",
      online = true,
      signal = signal,
      version = "1.10.01",
      edid = "DF020",
      audioInput = "HDMI",
      multicast = true,
      name = name,
      fixedArc = 0,
      selectedArc = 0,
      sac = sac,
      guestEnabled = false,
      guestBaud = 115200,
      guestBits = "8n1",
      irVoltage = 12,
      phy = "Copper",
      pins = { PIN, PIN },
      ipMode = "DHCP",
      mac = "6C:DF:FB:00:00:" .. mac,
      ip = "192.168.20." .. host,
      gateway = "192.168.20.1",
      mask = "255.255.255.0",
    }
  end
  T.eq("one encoder, whose name has a space", Protocol.parseEndpointStatus("ENC", hardware("get_enc_001_status.txt")), {
    encoder(1, "Source Player 01", 23, "03", true, "ARC"),
  })
  -- TOV GET ENC 000 STATUS: every encoder, each under an id row of its own.
  T.eq("every encoder in one block", Protocol.parseEndpointStatus("ENC", hardware("get_enc_000_status.txt")), {
    encoder(1, "Source Player 01", 23, "03", true, "ARC"),
    encoder(2, "Media Server 002", 32, "04", false, "Off"),
    encoder(3, "Encoder 003", 115, "05", true, "ARC"),
  })
end

T.section("TOV GET DEC n STATUS as a controller printed it")
do
  local function decoder(id, name, host, mac, more)
    local dec = {
      id = id,
      type = "X4UH-KVM-ERX",
      online = true,
      hpd = true,
      version = "1.10.01",
      mode = "MX",
      resolution = 0,
      rotate = 0,
      name = name,
      multicast = true,
      videoOutput = false,
      muted = false,
      sac = "ARC",
      osp = 4,
      guestEnabled = true,
      guestBaud = 9600,
      guestBits = "8n1",
      irVoltage = 12,
      phy = "Copper",
      pins = { PIN, PIN },
      ipMode = "DHCP",
      mac = "6C:DF:FB:00:00:" .. mac,
      ip = "192.168.20." .. host,
      gateway = "192.168.20.1",
      mask = "255.255.255.0",
    }
    for key, value in pairs(more) do
      dec[key] = value
    end
    return dec
  end
  local third = { fixed = sources(2, 2, 0, 0, 2, 0), selected = sources(2, 2, 0, 0, 2, 0) }
  local details = Protocol.parseEndpointStatus("DEC", hardware("get_dec_003_status.txt"))
  third.videoOutput = true
  T.eq("one decoder, its port set GUEST ON at 9600", details, { [3] = decoder(3, "Zone 3", 176, "08", third) })
  -- TOV GET DEC 0 STATUS: every decoder, each under an id row of its own.
  third.videoOutput = false
  T.eq("every decoder in one block", Protocol.parseEndpointStatus("DEC", hardware("get_dec_000_status.txt")), {
    decoder(1, "Main Screen", 172, "06", {
      hpd = false,
      sac = "Off",
      guestEnabled = false,
      guestBaud = 115200,
      fixed = sources(1, 1, 0, 1, 1, 0),
      selected = sources(1, 1, 1, 1, 1, 1),
    }),
    decoder(2, "Zone 2", 175, "07", { fixed = sources(3, 3, 0, 0, 3, 0), selected = sources(3, 3, 0, 0, 3, 0) }),
    decoder(3, "Zone 3", 176, "08", third),
  })
end

T.section("A controller's other blocks are not status blocks")
do
  for _, name in ipairs({ "get_gpio_1_status.txt", "get_search_status.txt", "get_wall_01_status.txt", "help.txt" }) do
    local lines = hardware(name)
    T.eq(name .. " is no system status", Protocol.parseStatus(lines), nil)
    T.eq(
      name .. " holds no endpoint",
      { Protocol.parseEndpointStatus("ENC", lines), Protocol.parseEndpointStatus("DEC", lines) },
      { {}, {} }
    )
    T.eq(name .. " is no error", { Protocol.responseError(lines), Protocol.isResetQuestion(lines) }, { nil, false })
  end
  -- The greeting names the firmware and is framed like a block.
  local greeting = received(
    "\r\n"
      .. string.rep("=", 64)
      .. "\r\nWelcome To X4UH-CB Terminal Control System\r\nFW Version: 1.10.03\r\n"
      .. 'Type "HELP" For More Information\r\n'
      .. string.rep("=", 64)
      .. "\r\nX4UH-CB> "
  )
  T.eq("nor is the greeting", Protocol.parseStatus(greeting), nil)
  T.truthy("which ends in a prompt", Protocol.isPrompt(greeting[#greeting]))
end

T.section("An endpoint name that reads like part of the block")
do
  -- The name is free text and the last column of the id row, so it can end like
  -- the block's title line or hold the firmware line's label.
  local function renamed(file, from, to)
    local lines = fixture(file)
    for i, line in ipairs(lines) do
      if line:sub(-#from) == from then
        lines[i] = line:sub(1, -#from - 1) .. to
      end
    end
    return lines
  end
  local decoderBlock = renamed("get_dec_003_status.txt", "RX3-IN0058", "Lobby Info")
  local dec = Protocol.parseEndpointStatus(Protocol.Kind.DECODER, decoderBlock)[3] or {}
  T.eq("a decoder whose name ends in Info", dec.name, "Lobby Info")
  T.eq("keeps the rows under its id row", { dec.videoOutput, dec.muted, dec.selected, dec.mac }, {
    true,
    false,
    { video = 1, audio = 1, ir = 1, serial = 1, usb = 1, cec = 1 },
    "6C:DF:FB:09:80:B5",
  })
  local encoderBlock = renamed("get_enc_002_status.txt", "TX4-1660 IN0058", "Kiosk Info")
  local enc = Protocol.parseEndpointStatus(Protocol.Kind.ENCODER, encoderBlock)[2] or {}
  T.eq(
    "an encoder whose name does",
    { enc.name, enc.version, enc.mac },
    { "Kiosk Info", "1.10.02", "6C:DF:FB:05:96:54" }
  )
  decoderBlock = renamed("get_dec_003_status.txt", "RX3-IN0058", "FW Version: 2")
  dec = Protocol.parseEndpointStatus(Protocol.Kind.DECODER, decoderBlock)[3] or {}
  T.eq("a name with the firmware label in it", { dec.name, dec.mac }, { "FW Version: 2", "6C:DF:FB:09:80:B5" })
end

T.section("Responses")
do
  T.eq("error text", Protocol.responseError({ "[ERROR]Decoder 999 does not exist." }), "Decoder 999 does not exist.")
  T.eq("success", Protocol.responseError({ "[SUCCESS]Set decoder 001 video from encoder 001." }), nil)
  T.eq("data block", Protocol.responseError(fixture("get_status.txt")), nil)
  T.eq(
    "refused by one endpoint of all, done by the others",
    Protocol.responseError({ "[ERROR]Decoder 002 is offline.", "[SUCCESS]Set all decoders from encoder 002." }),
    nil
  )
  T.eq(
    "refused by every one",
    Protocol.responseError({ "[ERROR]Decoder 001 is offline.", "[ERROR]Decoder 002 is offline." }),
    "Decoder 001 is offline."
  )
  -- As a controller sent them: the echo of the command, the reply, an empty line.
  T.eq(
    "an error behind its echo",
    Protocol.responseError(
      received('TOV GET INVALID\r\n[ERROR]Unknown parameter. Type "HELP" for more reference.\r\n\r\n')
    ),
    'Unknown parameter. Type "HELP" for more reference.'
  )
  T.eq(
    "a success behind its echo",
    Protocol.responseError(received("TOV GET GPIO 1 LEVEL\r\n[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\n")),
    nil
  )
  -- The verdict on EXITGUEST is the first thing the output behind it says.
  T.eq(
    "as a command line in guest mode prints it",
    Protocol.exitVerdict(received("\r\n[SUCCESS]Exit guest.\r\n")),
    "[SUCCESS]Exit guest."
  )
  T.eq(
    "an error is a verdict too",
    Protocol.exitVerdict({ "[ERROR]Command not found.  " }),
    "[ERROR]Command not found."
  )
  T.eq(
    "behind a prompt that was waiting on its line",
    Protocol.exitVerdict({ "X4UH-CB> X4UH-CB> [SUCCESS]Exit guest." }),
    "[SUCCESS]Exit guest."
  )
  T.eq(
    "behind prompts and empty lines of their own",
    Protocol.exitVerdict({ "", "X4UH-CB> ", "  ", "[SUCCESS]Exit guest." }),
    "[SUCCESS]Exit guest."
  )
  T.eq(
    "behind the echo of EXITGUEST",
    Protocol.exitVerdict({ "X4UH-CB> EXITGUEST", "[SUCCESS]Exit guest.", "" }),
    "[SUCCESS]Exit guest."
  )
  T.eq(
    "not behind another command's echo: that verdict is another client's",
    Protocol.exitVerdict(received("TOV GET GPIO 1 LEVEL\r\n[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\n")),
    nil
  )
  T.eq(
    "nor behind another command typed on the line EXITGUEST was echoed on",
    Protocol.exitVerdict({ "X4UH-CB> EXITGUESTTOV FOO", "[ERROR]Command not found." }),
    nil
  )
  T.eq("nor in the middle of a line", Protocol.exitVerdict({ "see [SUCCESS]Exit guest." }), nil)
  T.eq("nor behind a block's rule", Protocol.exitVerdict({ string.rep("=", 64), "[SUCCESS]x" }), nil)
  T.eq(
    "nor in the echo of EXITGUEST in other letters",
    Protocol.exitVerdict({ "exitguest", "[SUCCESS]Exit guest." }),
    nil
  )
  T.eq("a prompt alone is none", Protocol.exitVerdict({ "", "X4UH-CB> " }), nil)
  T.eq("nor is nothing", { Protocol.exitVerdict({}), Protocol.exitVerdict(nil) }, {})
  T.falsy("a prompt with a command echoed behind it", Protocol.isPrompt("X4UH-CB> TOV GET WALL 01 STATUS"))
  T.truthy("prompt", Protocol.isPrompt("X4UH-CB>"))
  T.truthy("prompt with trailing space", Protocol.isPrompt("X4UH-CB> "))
  T.truthy("other models", Protocol.isPrompt("X1H-CB>"))
  T.falsy("status section marker", Protocol.isPrompt("    >>"))
  T.falsy("text", Protocol.isPrompt("Domain Name"))
  T.truthy("prompts run together", Protocol.isPrompt("X4UH-CB> X4UH-CB> "))
  T.falsy("prompt then text", Protocol.isPrompt("X4UH-CB> TOV GET STATUS"))
  T.falsy("empty", Protocol.isPrompt(""))
  T.falsy("blank", Protocol.isPrompt("   "))
  for _, scope in ipairs({ "system", "network config", "system and network" }) do
    local question =
      string.format('Sure to RESET %s to default settings? Type "Yes" after next prompt to confirm...', scope)
    T.truthy("reset question: " .. scope, Protocol.isResetQuestion({ question, "" }))
  end
  T.falsy("a reply that is no question", Protocol.isResetQuestion({ "[SUCCESS]RESET process ignored.", "" }))
end

T.section("Output split at its prompts")
do
  local function framed(buffer)
    local bodies, rest = Protocol.frame(buffer)
    return { bodies, rest }
  end
  T.eq("a prompt at the end", framed("[SUCCESS]ok\r\n\r\nX4UH-CB> "), { { "[SUCCESS]ok\n" }, "" })
  T.eq("a prompt with no space behind it yet", framed("[SUCCESS]ok\r\nX4UH-CB>"), { { "[SUCCESS]ok" }, "" })
  T.eq("another model's prompt", framed("ok\r\nX1H-CB> "), { { "ok" }, "" })
  T.eq("a prompt and then text on its line", framed("one\r\nX4UH-CB> TOV GET"), { { "one" }, "TOV GET" })
  T.eq(
    "two units and the start of a third",
    framed("TOV FOO\r\n[ERROR]Command not found.\r\n\r\nX4UH-CB> TOV\r\n[ERROR]Command not found.\r\n\r\nX4UH-CB> TO"),
    { { "TOV FOO\n[ERROR]Command not found.\n", "TOV\n[ERROR]Command not found.\n" }, "TO" }
  )
  T.eq("two prompts on one line are one end", framed("one\r\nX4UH-CB> X4UH-CB> "), { { "one" }, "" })
  T.eq("and three", framed("one\r\nX4UH-CB> X4UH-CB> X4UH-CB> two"), { { "one" }, "two" })
  T.eq("a prompt line with a CR LF behind it", framed("one\r\nX4UH-CB> \r\ntwo"), { { "one" }, "\ntwo" })
  T.eq("a prompt on each of two lines", framed("one\r\nX4UH-CB> \r\nX4UH-CB> "), { { "one", "" }, "" })
  T.eq("the empty line in front of a prompt stays", framed("one\r\n\r\n\r\nX4UH-CB> "), { { "one\n\n" }, "" })
  T.eq("an indented prompt", framed("one\r\n \tX4UH-CB> "), { { "one" }, "" })
  T.eq("a buffer that starts with a prompt", framed("X4UH-CB> TOV"), { { "" }, "TOV" })
  T.eq("a bare CR's answer", framed("\r\nX4UH-CB> "), { { "" }, "" })
  T.eq("no prompt", framed("one\r\ntwo"), { {}, "one\ntwo" })
  T.eq("nothing", framed(""), { {}, "" })
  T.eq("half a prompt", framed("one\r\nX4UH-CB"), { {}, "one\nX4UH-CB" })
  T.eq("a bare LF and a bare CR end a line too", framed("one\ntwo\rthree\r\nX4UH-CB> "), { { "one\ntwo\nthree" }, "" })
  T.eq("a lone CR at the end may be half of a CR LF", framed("one\r"), { {}, "one\r" })
  T.eq("behind a prompt as well", framed("one\r\nX4UH-CB> two\r"), { { "one" }, "two\r" })
  T.eq("so the LF that follows does not make a second line end", framed("one\r" .. "\nX4UH-CB> "), { { "one" }, "" })
  T.eq(
    "a prompt is not looked for in the middle of a line",
    framed("see X4UH-CB> here\r\n"),
    { {}, "see X4UH-CB> here\n" }
  )
  T.eq("a detail block's rows are not prompts", framed("    >>Fix    Vid /Aud\r\n    >>Sel    Vid\r\n"), {
    {},
    "    >>Fix    Vid /Aud\n    >>Sel    Vid\n",
  })
  T.eq("nor is its indented title", framed("              X4UH-CB Decoder Info\r\n"), {
    {},
    "              X4UH-CB Decoder Info\n",
  })

  -- Every block a controller printed is one unit, and the unit is the block.
  for _, name in ipairs({
    "get_status.txt",
    "get_dec_000_status.txt",
    "get_dec_003_status.txt",
    "get_enc_000_status.txt",
    "get_enc_001_status.txt",
    "get_gpio_1_status.txt",
    "get_search_status.txt",
    "get_wall_01_status.txt",
    "help.txt",
  }) do
    local file = assert(io.open(HERE .. "/fixtures/hardware/" .. name, "rb"))
    local text = file:read("*a")
    file:close()
    local bodies, rest = Protocol.frame(text .. "\r\nX4UH-CB> ")
    T.eq(name .. " and a prompt are one unit", { #bodies, rest }, { 1, "" })
    T.eq(name .. " is that unit", bodies[1], (text:gsub("\r\n", "\n"):gsub("\r", "\n")))
  end

  -- Where no line starts with a prompt but the last, it is the rule for the
  -- end of the buffer: the tail is a prompt, and what is in front of it the reply.
  local file = assert(io.open(HERE .. "/fixtures/hardware/get_dec_003_status.txt", "rb"))
  local stream = "TOV GET DEC 003 STATUS\r\n\r\n" .. file:read("*a") .. "\r\nX4UH-CB> "
  file:close()
  local differing = 0
  for length = 1, #stream do
    local prefix = stream:sub(1, length)
    local text = prefix:gsub("\r\n", "\n"):gsub("\r", "\n")
    local lastNewline = text:match(".*()\n")
    local tail = lastNewline and text:sub(lastNewline + 1) or text
    local bodies, rest = Protocol.frame(prefix)
    local same
    if Protocol.isPrompt(tail) then
      same = #bodies == 1 and bodies[1] == (lastNewline and text:sub(1, lastNewline - 1) or "") and rest == ""
    else
      same = #bodies == 0 and (rest:gsub("\r", "\n")) == text
    end
    if not same then
      differing = differing + 1
    end
  end
  T.eq("an echo, a block and its prompt, cut anywhere, split as the end-of-buffer rule splits them", differing, 0)
end

T.section("The echo of what was typed")
do
  local typed = "TOV GET GPIO 1 LEVEL"
  T.truthy("the line as typed", Protocol.isEchoOf(typed, typed))
  T.truthy("with space around it", Protocol.isEchoOf("  " .. typed .. " \t", typed))
  T.truthy("or around what was typed", Protocol.isEchoOf(typed, " " .. typed .. " "))
  T.falsy("in another letter case", Protocol.isEchoOf("tov get gpio 1 level", typed))
  T.falsy("another command", Protocol.isEchoOf("TOV GET GPIO 2 LEVEL", typed))
  T.falsy("more behind it", Protocol.isEchoOf(typed .. " NOW", typed))
  T.falsy("nothing typed", Protocol.isEchoOf(typed, nil))
  T.falsy("an empty line typed", Protocol.isEchoOf("", ""))
  T.falsy("spaces typed", Protocol.isEchoOf("   ", "   "))
  T.falsy("an empty line for something typed", Protocol.isEchoOf("", typed))

  -- Another client's keystrokes in front of it on the line.
  T.truthy("behind another client's keystrokes", Protocol.isEchoOf("TOV GE" .. typed, typed))
  T.eq("the shortest line looked for that way", Protocol.ECHO_SUFFIX_MIN, 8)
  T.truthy("eight characters behind keystrokes", Protocol.isEchoOf("TOTOV FOOX", "TOV FOOX"))
  T.falsy("seven are not looked for", Protocol.isEchoOf("TOTOV FOO", "TOV FOO"))
  T.truthy("but are still their own echo", Protocol.isEchoOf("TOV FOO", "TOV FOO"))
  T.falsy("the answer to a question behind keystrokes", Protocol.isEchoOf("TOV GENo", "No"))
  T.truthy("the answer to a question alone", Protocol.isEchoOf("No", "No"))
  T.falsy("the answer to a question at the end of a reply", Protocol.isEchoOf("Unknown parameter No", "No"))

  -- A line as long as what was typed, or longer, is its echo only where it
  -- ends with it. Two IR codes for one endpoint share more than their first
  -- 48 characters, and each comes back whole in its own echo.
  T.eq("the shortest a long line's echo may have been cut to", Protocol.ECHO_PREFIX, 48)
  local long = "TOV SET DEC 001 IR SEND " .. string.rep("0000 006D ", 40)
  local ours = "TOV SET DEC 001 IR SEND 0000 006D 0022 0002 0155 00AB 0015 0040 0015 0015"
  local theirs = "TOV SET DEC 001 IR SEND 0000 006D 0022 0002 0155 00AB 0015 0015 0015 0040"
  T.falsy("another command of the same length with the same first 53", Protocol.isEchoOf(theirs, ours))
  T.falsy("either way round", Protocol.isEchoOf(ours, theirs))
  T.falsy("one that differs in its last character only", Protocol.isEchoOf(ours:sub(1, -2) .. "6", ours))
  T.falsy("a longer one that starts with all of it", Protocol.isEchoOf(ours .. " 0015", ours))
  T.falsy("a longer one with the same first 48", Protocol.isEchoOf(long:sub(1, 60) .. "0015 0040", long:sub(1, 60)))
  T.falsy("a line that goes on differently behind its first 48", Protocol.isEchoOf(long:sub(1, 48) .. "?", long))
  T.falsy("different in the 48th", Protocol.isEchoOf(long:sub(1, 47) .. "?" .. long:sub(49), long))
  local exact = long:sub(1, 48)
  T.falsy("48 characters typed and more behind them", Protocol.isEchoOf(exact .. " and more", exact))
  T.falsy("47 typed and more behind them", Protocol.isEchoOf(exact:sub(1, 47) .. " and more", exact:sub(1, 47)))
  T.truthy("a long line whole, behind another client's keystrokes", Protocol.isEchoOf("TOV GE" .. long, long))

  -- A shorter line is the echo only as a long line's echo cut short: all of
  -- it is the start of what was typed, and it is 48 characters or more.
  T.truthy("a long line cut short", Protocol.isEchoOf(long:sub(1, 60), long))
  T.truthy("cut to 48 characters", Protocol.isEchoOf(long:sub(1, 48), long))
  T.truthy("cut by its last character", Protocol.isEchoOf(long:sub(1, -2), long))
  T.truthy("a line of 49 cut to 48", Protocol.isEchoOf(long:sub(1, 48), long:sub(1, 49)))
  T.falsy("but not to 47", Protocol.isEchoOf(long:sub(1, 47), long))
  T.falsy("nor a short line cut at all", Protocol.isEchoOf(typed:sub(1, -2), typed))
  T.falsy("cut short and different in it", Protocol.isEchoOf(long:sub(1, 30) .. "?" .. long:sub(32, 60), long))
  T.falsy("another command with the same first 48", Protocol.isEchoOf(long:sub(1, 60) .. "0015 0040", long))
  T.falsy("cut short behind another client's keystrokes", Protocol.isEchoOf("TOV GE" .. long:sub(1, 60), long))
  -- Which is also what a shorter command looks like when a longer one starts
  -- with all of it: the two cannot be told apart, and it counts as the echo.
  local short = "TOV SET DEC 003 SENDGUEST HEX 6B 61 20 30 31 20 66 66 0D"
  T.eq("a command of 56 characters", #short, 56)
  T.truthy("that a longer one starts with reads as the longer one's echo", Protocol.isEchoOf(short, short .. " 0A"))
  T.falsy("the longer one is not the shorter one's", Protocol.isEchoOf(short .. " 0A", short))
  T.falsy("one of 47 that a longer one starts with does not", Protocol.isEchoOf(short:sub(1, 47), short))

  -- The same rule written out, against lines made to sit on each of its edges.
  local function rule(line, to)
    local got, want = line:match("^%s*(.-)%s*$"), to:match("^%s*(.-)%s*$")
    if want == "" then
      return false
    end
    local ends = #got >= #want and got:sub(#got - #want + 1) == want
    local starts = #got < #want and want:sub(1, #got) == got
    return got == want or (ends and #want >= 8) or (starts and #got >= 48)
  end
  local state = 20261012
  local function random(n)
    state = (state * 16807) % 2147483647
    return state % n + 1
  end
  local function text(length)
    local out = {}
    for index = 1, length do
      out[index] = ({ "A", "B", " ", "0", "1" })[random(5)]
    end
    return table.concat(out)
  end
  local differing, echoes = {}, 0
  for _ = 1, 20000 do
    local to = text(random(70))
    local kind = random(7)
    local line
    if kind == 1 then
      line = to
    elseif kind == 2 then
      line = to:sub(1, random(#to))
    elseif kind == 3 then
      line = text(random(6)) .. to
    elseif kind == 4 then
      line = to .. text(random(6))
    elseif kind == 5 then
      local at = random(#to)
      line = to:sub(1, at - 1) .. "?" .. to:sub(at + 1)
    elseif kind == 6 then
      line = to:sub(1, random(#to)) .. text(random(5))
    else
      line = " " .. text(random(6)) .. to:sub(1, random(#to)) .. " "
    end
    local want = rule(line, to)
    echoes = echoes + (want and 1 or 0)
    if (Protocol.isEchoOf(line, to) and true or false) ~= want and #differing < 3 then
      differing[#differing + 1] = { line, to }
    end
  end
  T.eq("20000 lines, cut, lengthened and changed: each is an echo exactly where the rule says", differing, {})
  T.check("many of them echoes", echoes > 4000 and echoes < 16000, echoes)
end

T.section("Output split at its prompts, where what was typed starts like one")
do
  local function framed(buffer, typed)
    local bodies, rest = Protocol.frame(buffer, typed)
    return { bodies, rest }
  end
  local typed = "X4UH-CB> TOV GET STATUS"
  local reply = typed .. "\r\n[ERROR]Command not found.\r\n\r\nX4UH-CB> "
  T.eq("its echo does not end a unit", framed(reply, typed), {
    { "X4UH-CB> TOV GET STATUS\n[ERROR]Command not found.\n" },
    "",
  })
  T.eq("as it would with nothing known to have been typed", framed(reply), {
    { "", "TOV GET STATUS\n[ERROR]Command not found.\n" },
    "",
  })
  T.eq("nor does as much of it as has arrived", framed("X4UH-CB> TOV GE", typed), { {}, "X4UH-CB> TOV GE" })
  T.eq("down to its first word", framed("X4UH-CB> ", typed), { {}, "X4UH-CB> " })
  T.eq("but a line that is not going to be it does", framed("X4UH-CB> TOV FOO", typed), { { "" }, "TOV FOO" })
  T.eq("behind a prompt on its line", framed("one\r\nX4UH-CB> " .. reply, typed), {
    { "one", "X4UH-CB> TOV GET STATUS\n[ERROR]Command not found.\n" },
    "",
  })
  T.eq("behind a prompt, as far as it has arrived", framed("one\r\nX4UH-CB> X4UH-CB> TOV", typed), {
    { "one" },
    "X4UH-CB> TOV",
  })
  T.eq("the echo comes once: the prompt behind the reply is a prompt", framed(reply .. "X4UH-CB> ", typed), {
    { "X4UH-CB> TOV GET STATUS\n[ERROR]Command not found.\n" },
    "",
  })
  T.eq("a word and a mark", framed("A>B\r\n[ERROR]Command not found.\r\n\r\nX4UH-CB> ", "A>B"), {
    { "A>B\n[ERROR]Command not found.\n" },
    "",
  })
  T.eq("behind a prompt too", framed("one\r\nX4UH-CB> A>B\r\ntwo\r\nX4UH-CB> ", "A>B"), {
    { "one", "A>B\ntwo" },
    "",
  })
  T.eq("the prompt itself, typed", framed("X4UH-CB>\r\n[ERROR]Command not found.\r\n\r\nX4UH-CB> ", "X4UH-CB>"), {
    { "X4UH-CB>\n[ERROR]Command not found.\n" },
    "",
  })
  local long = "X4UH-CB> TOV SET DEC 001 IR SEND " .. string.rep("0000 006D ", 40)
  T.eq("a long one cut short", framed(long:sub(1, 60) .. "\r\n[SUCCESS]ok\r\n\r\nX4UH-CB> ", long), {
    { long:sub(1, 60) .. "\n[SUCCESS]ok\n" },
    "",
  })

  -- What was typed makes no difference unless it starts like a prompt.
  local file = assert(io.open(HERE .. "/fixtures/hardware/get_dec_003_status.txt", "rb"))
  local block = file:read("*a")
  file:close()
  local stream = "X4UH-CB> TOV GET DEC 003 STATUS\r\n\r\n"
    .. block
    .. "\r\nX4UH-CB> X4UH-CB> TOV FOO\r\n[ERROR]Command not found.\r\n\r\nX4UH-CB> "
  local differing = 0
  for length = 1, #stream do
    local prefix = stream:sub(1, length)
    for _, other in ipairs({ "TOV GET DEC 003 STATUS", "TOV FOO", "No", "   ", ">>Fix", "X4UH-CB TOV" }) do
      if not T.deepEqual(framed(prefix, other), framed(prefix)) then
        differing = differing + 1
      end
    end
  end
  T.eq("for a line that does not, cut anywhere, the split is the same as with nothing typed", differing, 0)
end

T.section("The greeting")
do
  local rule = string.rep("=", 64)
  T.truthy(
    "what a controller prints when a connection opens",
    Protocol.isGreeting(
      received(
        "\r\n"
          .. rule
          .. "\r\nWelcome To X4UH-CB Terminal Control System\r\nFW Version: 1.10.03\r\n"
          .. 'Type "HELP" For More Information\r\n'
          .. rule
          .. "\r\n"
      )
    )
  )
  T.truthy("another model's", Protocol.isGreeting({ "Welcome To X1H-CB Terminal Control System" }))
  T.truthy("indented", Protocol.isGreeting({ "", "  Welcome To X4UH-CB Terminal Control System  " }))
  T.falsy("a prompt alone", Protocol.isGreeting({}))
  T.falsy("an empty line", Protocol.isGreeting({ "" }))
  T.falsy("no lines", Protocol.isGreeting(nil))
  T.falsy("a status block", Protocol.isGreeting(hardware("get_status.txt")))
  T.falsy("an error", Protocol.isGreeting({ "[ERROR]Command not found.", "" }))
  T.falsy("the title in a longer line", Protocol.isGreeting({ "[ERROR]Welcome To X4UH-CB Terminal Control System." }))
  T.falsy("a title with no model in it", Protocol.isGreeting({ "Welcome To Terminal Control System" }))
end

T.section("Command builders")
do
  T.eq("switch", Protocol.switch(3, 2, Protocol.Signal.VIDEO), "TOV SET DEC 003 SWITCH 002 VIDEO")
  T.eq("switch no source", Protocol.switch(12, 0, Protocol.Signal.AUDIO), "TOV SET DEC 012 SWITCH 000 AUDIO")
  T.eq("output off", Protocol.decoderOutput(1, false), "TOV SET DEC 001 OUTPUT OFF")
  T.eq("mute", Protocol.decoderMute(1, true), "TOV SET DEC 001 OUTPUT MUTE ON")
  T.eq("resolution", Protocol.decoderResolution(4, 8), "TOV SET DEC 004 OUTPUT RESOLUTION 08")
  T.eq("ir", Protocol.irSend(Protocol.Kind.DECODER, 3, "0000 006D"), "TOV SET DEC 003 IR SEND 0000 006D")
  T.eq(
    "guest config",
    Protocol.guestConfig(Protocol.Kind.ENCODER, 1, 5, "8n1"),
    "TOV SET ENC 001 GUEST ON BR 5 BIT 8n1"
  )
  T.eq("relay", Protocol.relay(Protocol.Kind.DECODER, 2, 1, true), "TOV SET DEC 002 RELAY 1 CLOSE")
  T.eq("io", Protocol.ioOutput(Protocol.Kind.ENCODER, 2, 2, true), "TOV SET ENC 002 IO 2 OUT 1")
  T.eq("gpio", Protocol.gpioLevel(1, true), "TOV SET GPIO 01 LEVEL High")
  T.eq("identify", Protocol.identify(Protocol.Kind.ENCODER, 9), "TOV SET ENC 009 LED ON 90")
  T.eq("wall preset", Protocol.applyWallPreset(1, 2), "TOV APPLY WALL 01 PRESET 02")
  T.eq("status", Protocol.getEndpointStatus(Protocol.Kind.DECODER, 3), "TOV GET DEC 003 STATUS")
  local hex = Protocol.sendGuestHex(Protocol.Kind.DECODER, 1, "Hi\r")
  T.eq("send guest hex", hex, { "TOV SET DEC 001 SENDGUEST HEX 48 69 0D" })
  -- A controller refuses more than 200 characters of hex, spaces included.
  local long = Protocol.sendGuestHex(Protocol.Kind.DECODER, 1, string.rep("0123456789", 20))
  T.eq("200 bytes go out in four commands", #long, 4)
  local sent = {}
  for i, command in ipairs(long) do
    local message = command:match("^TOV SET DEC 001 SENDGUEST HEX (.+)$")
    T.check("command " .. i .. " is one a controller takes", #message <= 200, #message)
    sent[i] = Protocol.fromHex(message)
  end
  T.eq("with every byte, in order", table.concat(sent), string.rep("0123456789", 20))
end

T.section("Raw command guard")
do
  T.truthy("system reset", Protocol.isDenied("TOV SET RESET ALL"))
  T.truthy("lowercase", Protocol.isDenied("tov set reset"))
  T.truthy("controller reboot", Protocol.isDenied("TOV SET REBOOT"))
  T.truthy("controller reboot with trailing text", Protocol.isDenied("TOV SET REBOOT NOW"))
  T.truthy("in lowercase too", Protocol.isDenied("tov set reboot 1"))
  T.truthy("network", Protocol.isDenied("TOV SET NETWORK TELNET OFF"))
  T.truthy("wipe endpoints", Protocol.isDenied("TOV ADD DEV RESET"))
  T.truthy("delete endpoint", Protocol.isDenied("TOV SET DEC 003 DELETE"))
  T.truthy("renumber", Protocol.isDenied("TOV SET ENC 001 ID 005"))
  T.truthy("guest hijack", Protocol.isDenied("TOV SET DEC 003 GUEST"))
  T.truthy("preset apply", Protocol.isDenied("TOV SET ENC PRESET APPLY"))
  T.falsy("endpoint reboot", Protocol.isDenied("TOV SET DEC 003 REBOOT"))
  T.falsy("switch", Protocol.isDenied("TOV SET DEC 003 SWITCH 001 ALL"))
  T.falsy("guest config", Protocol.isDenied("TOV SET DEC 003 GUEST ON BR 5 BIT 8n1"))
end

T.section("IR codes")
do
  T.eq("normalizes", Protocol.normalizePronto(" 0000 006d\n0000  0022 0157 "), "0000 006D 0000 0022 0157")
  local _, err = Protocol.normalizePronto("0000 006D zz")
  T.contains("rejects non-hex", err, "not a 4-digit hex word")
  local _, tooShort = Protocol.normalizePronto("0000")
  T.contains("rejects short", tooShort, "too short")
  local _, tooLong = Protocol.normalizePronto(string.rep("0000 ", Protocol.MAX_IR_WORDS + 1))
  T.contains("rejects oversized", tooLong, "at most")
end

T.section("IR codes that repeat")
do
  local FRAME = " 0030 0010 0010 0030 0030 0010 0010 0130"
  T.eq(
    "a repeating part is joined",
    Protocol.repeatPronto("0000 006C 0000 0004" .. FRAME, 5),
    "0000 006C 0000 0014" .. FRAME:rep(5)
  )
  T.eq(
    "so is a code sent whole each time",
    Protocol.repeatPronto("0000 006C 0004 0000" .. FRAME, 3),
    "0000 006C 000C 0000" .. FRAME:rep(3)
  )
  T.eq(
    "the part sent once per press stays single",
    Protocol.repeatPronto("0000 006D 0002 0001 0157 00AC 0015 05EF 0157 0E4C", 3),
    "0000 006D 0002 0003 0157 00AC 0015 05EF" .. (" 0157 0E4C"):rep(3)
  )
  T.eq(
    "one copy is the code itself",
    Protocol.repeatPronto("0000 006C 0000 0004" .. FRAME, 1),
    "0000 006C 0000 0004" .. FRAME
  )

  -- 34 pairs: five copies make 344 words, and six would make 412.
  local long = Protocol.repeatPronto("0000 006D 0022 0000" .. (" 0015 0016"):rep(33) .. " 0015 05EF", 10)
  T.eq("no more copies than fit", { long:sub(1, 19), #long }, { "0000 006D 00AA 0000", 344 * 5 - 1 })
  T.eq("which is a code the controller takes", Protocol.normalizePronto(long), long)
  local whole = "0000 006D 00C1 0000" .. (" 0015 0016"):rep(193)
  T.eq("one that fills the line is sent once", Protocol.repeatPronto(whole, 3), whole)

  T.eq("a predefined format holds no pairs", Protocol.repeatPronto("5000 0073 0000 0001 0005 000C", 3), nil)
  T.eq("nor does a header that does not match", Protocol.repeatPronto("0000 006C 0000 0005" .. FRAME, 3), nil)
  T.eq("or one that declares none", Protocol.repeatPronto("0000 006C 0000 0000", 3), nil)
end

T.section("Serial settings")
do
  T.eq("typical", Protocol.parseSerialSettings("9600 8 none 1 none 232"), {
    baud = 9600,
    dataBits = 8,
    parity = "n",
    stopBits = 1,
  })
  T.eq("missing flow", Protocol.parseSerialSettings("115200 8 Even 2"), {
    baud = 115200,
    dataBits = 8,
    parity = "e",
    stopBits = 2,
  })
  T.eq("garbage", Protocol.parseSerialSettings("fast"), nil)
  T.eq("baud index", Protocol.baudIndex(9600), 5)
  T.eq("unsupported baud", Protocol.baudIndex(14400), nil)
  T.eq("bit spec", Protocol.bitSpec({ baud = 9600, dataBits = 7, parity = "e", stopBits = 1 }), "7e1")
  T.eq("bad bit spec", Protocol.bitSpec({ baud = 9600, dataBits = 9, parity = "n", stopBits = 1 }), nil)
end

T.section("Byte helpers")
do
  T.eq("to hex", Protocol.toHexBytes("\0\255A"), "00 FF 41")
  T.eq("from hex spaced", Protocol.fromHex("48 65 0d"), "He\r")
  T.eq("from hex 0x", Protocol.fromHex("0x48,0x65"), "He")
  T.eq("from hex odd", Protocol.fromHex("486"), nil)
  T.eq("from hex not hex", Protocol.fromHex("zz"), nil)
  T.eq("unescape", Protocol.unescape("PWR\\r\\nON"), "PWR\r\nON")
  T.eq("unescape hex and decimal", Protocol.unescape("\\x02A\\003"), "\2A\3")
  T.eq("escaped backslash before a letter", Protocol.unescape("a\\\\n"), "a\\n")
  T.eq("unknown escape kept", Protocol.unescape("\\q"), "\\q")
end

T.finish()
