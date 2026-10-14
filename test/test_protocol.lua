-- Pins the ToVi CLI parsers and command builders to the literal responses in the
-- vendor API reference (FW 1.10.03). The status blocks pad their columns with runs
-- of spaces and a tab, so parsing must not depend on exact spacing; these fixtures
-- are byte-exact copies.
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

T.section("TOV GET STATUS")
do
  local status = Protocol.parseStatus(fixture("get_status.txt"))
  T.truthy("parses", status)
  --- @cast status -nil
  T.eq("firmware", status.firmware, "1.10.03(L)")
  T.eq("power", status.power, "On")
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
  })
  T.eq("telnet port", status.telnetPort, 23)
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
  T.eq("ip", enc.ip, "169.254.10.2")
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
  T.eq("mac", dec.mac, "6C:DF:FB:09:80:B5")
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
  local long = Protocol.sendGuestHex(Protocol.Kind.DECODER, 1, string.rep("A", Protocol.MAX_SERIAL_CHUNK + 1))
  T.eq("send guest hex chunks", #long, 2)
  for i, command in ipairs(long) do
    T.check("chunk " .. i .. " fits the buffer", #command <= Protocol.MAX_COMMAND_LENGTH, #command)
  end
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
