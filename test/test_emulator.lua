-- Pins the in-process ToVi emulator (tovi_fixtures.lua) to the vendor API
-- reference for FW 1.10.03, so the driver tests run against what a controller is
-- documented to print:
--   * the status and detail blocks, byte for byte against the reference's examples;
--   * a reply, an empty line, and the prompt; the prompt alone for a bare CR;
--   * every reply the reference gives word for word for a command the driver can
--     send, the error family each kind of unknown input gets, HELP, and the three
--     RESET questions with their answers;
--   * the settings the status blocks read back, the guest-port configuration
--     among them;
-- and to the two things real controllers did that the reference does not have:
-- refusing an RS-232 route to a decoder whose port is set GUEST ON, and not
-- knowing SENDGUEST on older firmware. The options a test can turn are pinned
-- here too: the prompt straight after a reply, the greeting, and guest mode that
-- belongs to the client that asked for it.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_emulator.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local
local Protocol = require("tovi.protocol")

local PROMPT = "X4UH-CB> "
local UNKNOWN = ' unknow param. Type "HELP" for more reference.'
local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "."

--- A reference example as a controller sends it: every line ends CR LF.
local function reference(name)
  local file = assert(io.open(HERE .. "/fixtures/" .. name, "r"))
  local text = file:read("*a")
  file:close()
  return (text:gsub("\r?\n", "\r\n"))
end

--- What the command line prints for a reply: the reply, an empty line, the prompt.
local function framed(reply)
  return reply .. "\r\n\r\n" .. PROMPT
end

--- An emulator with one client connected to it.
--- @param opts table|nil Emulator options.
--- @return table bench { emu, client, connect = fn, send = fn, ask = fn, lines = fn, close = fn }
local function bench(opts)
  local emu = Fixtures.emulator(opts)
  local net = Fixtures.network(emu)
  local b = { emu = emu }

  --- Connects another client; `received` collects what it is sent.
  function b.connect()
    local client = net.connect()
    client.received = ""
    client:OnRead(function(_, text)
      client.received = client.received .. text
    end)
    Local.advance(20)
    return client
  end

  --- Writes bytes and returns what the client is sent in answer.
  function b.send(bytes, client)
    client = client or b.client
    client.received = ""
    client:Write(bytes)
    Local.advance(20)
    return client.received
  end

  --- Sends one command line and returns what the client is sent in answer.
  function b.ask(command, client)
    return b.send(command .. "\r", client)
  end

  --- The same, as the lines a session hands to the driver's parsers.
  function b.lines(command)
    local lines = {}
    for line in b.ask(command):gmatch("(.-)\r\n") do
      lines[#lines + 1] = line
    end
    return lines
  end

  function b.close()
    net.restore()
  end

  b.client = b.connect()
  return b
end

T.section("The status blocks are the reference's, byte for byte")
do
  local b = bench({
    encoders = { [2] = { name = "TX4-1660 IN0058", signal = false }, [4] = { signal = false } },
    decoders = { [3] = { name = "RX3-IN0058", source = 1 }, [5] = { source = 1, hdmi = false } },
  })
  b.emu.encoders[2].mac = "6C:DF:FB:05:96:54"
  b.emu.decoders[3].mac = "6C:DF:FB:09:80:B5"
  T.eq("TOV GET STATUS", b.ask("TOV GET STATUS"), reference("get_status.txt") .. "\r\n" .. PROMPT)
  T.eq("which ignores trailing text", b.ask("TOV GET STATUS BAD"), reference("get_status.txt") .. "\r\n" .. PROMPT)
  T.eq(
    "TOV GET ENC 002 STATUS",
    b.ask("TOV GET ENC 002 STATUS"),
    reference("get_enc_002_status.txt") .. "\r\n" .. PROMPT
  )
  T.eq(
    "TOV GET DEC 003 STATUS",
    b.ask("TOV GET DEC 003 STATUS"),
    reference("get_dec_003_status.txt") .. "\r\n" .. PROMPT
  )
  b.close()
end

T.section("A reply, an empty line, and the prompt")
do
  local b = bench()
  local success = "[SUCCESS]Set decoder 001 from encoder 001."
  T.eq("after a success", b.ask("TOV SET DEC 001 SWITCH 001 ALL"), success .. "\r\n\r\n" .. PROMPT)
  T.eq("after an error", b.ask("TOV GET ENC 999 STATUS"), "[ERROR]Encoder 999 does not exist.\r\n\r\n" .. PROMPT)
  T.eq("a bare CR gets the prompt alone", b.ask(""), PROMPT)
  T.eq("CR LF ends a command as CR does", b.send("TOV SET DEC 001 SWITCH 001 ALL\r\n"), framed(success))
  local block = string.rep("=", 64) .. "\r\n\r\n" .. PROMPT
  T.eq("a block ends with its own empty line", b.ask("TOV GET STATUS"):sub(-#block), block)

  -- The reference's one captured session has no empty line in front of the prompt.
  b.emu.blankBeforePrompt = false
  T.eq("the prompt straight after a reply", b.ask("TOV SET DEC 001 SWITCH 001 ALL"), success .. "\r\n" .. PROMPT)
  T.eq("leaves a block as it was", b.ask("TOV GET STATUS"):sub(-#block), block)
  T.eq("and a bare CR too", b.ask(""), PROMPT)
  b.close()
end

T.section("What a connection is greeted with")
do
  local b = bench()
  T.eq("a welcome line and the prompt", b.client.received, "\r\nWelcome to X4UH-CB\r\n" .. PROMPT)
  b.close()
  b = bench({ banner = "prompt" })
  T.eq("the prompt alone", b.client.received, PROMPT)
  b.close()
  b = bench({ banner = false })
  T.eq("or nothing", b.client.received, "")
  T.eq("on a command line that works all the same", b.ask(""), PROMPT)
  b.close()
end

T.section("Replies the reference gives word for word")
do
  local b = bench()
  for _, case in ipairs({
    { "TOV SET DEC 001 SWITCH 001 ALL", "[SUCCESS]Set decoder 001 from encoder 001." },
    { "TOV SET DEC 001 SWITCH 001 VIDEO", "[SUCCESS]Set decoder 001 video from encoder 001." },
    { "TOV SET DEC 001 SWITCH 001 AUDIO", "[SUCCESS]Set decoder 001 audio from encoder 001." },
    { "TOV SET DEC 001 SWITCH 001 IR", "[SUCCESS]Set decoder 001 ir from encoder 001." },
    { "TOV SET DEC 001 SWITCH 001 RS232", "[SUCCESS]Set decoder 001 serial from encoder 001." },
    { "TOV SET DEC 001 SWITCH 001 USB", "[SUCCESS]Set decoder 001 usb from encoder 001." },
    { "TOV SET DEC 001 SWITCH 001 CEC", "[SUCCESS]Set decoder 001 cec from encoder 001." },
    { "TOV SET DEC 001 OUTPUT OFF", "[SUCCESS]Set decoder 001 output off." },
    { "TOV SET DEC 001 OUTPUT MUTE OFF", "[SUCCESS]Set decoder 001 output mute off." },
    { "TOV SET DEC 001 OUTPUT OSD OFF", "[SUCCESS]Hide OSD on decoder 001." },
    { "TOV SET DEC 001 OUTPUT RESOLUTION 00", "[SUCCESS]Set decoder 001 resolution to Bypass." },
    { "TOV SET DEC 001 MODE MX", "[SUCCESS]Set decoder 001 to matrix mode." },
    { "TOV SET DEC 001 IO 1 OUT 0", "[SUCCESS]Set decoder 001 IO 1 output level 0." },
    { "TOV SET DEC 001 IO 2 OUT 0", "[SUCCESS]Set decoder 001 IO 2 output level 0." },
    { "TOV SET DEC 001 RELAY 1 OPEN", "[SUCCESS]Set decoder 001 Relay 1 open." },
    { "TOV SET DEC 001 RELAY 2 OPEN", "[SUCCESS]Set decoder 001 Relay 2 open." },
    { "TOV SET DEC 001 CEC SEND 40 04", "[SUCCESS]Send CEC data to decoder 001 done." },
    { "TOV SET DEC 001 IR SEND 0000 0000", "[SUCCESS]Send IR data to decoder 001 done." },
    { "TOV SET DEC 001 LED ON 90", "[SUCCESS]Set output 001 LED 90 seconds auto off." },
    { "TOV SET DEC 001 REBOOT", "[SUCCESS]Set decoder 001 reboot and apply all the new config." },
    { "TOV SET DEC 001 GUEST OFF BR 9 BIT 8n1", "[SUCCESS]Set serial guest mode config done." },
    { "TOV SET DEC 001 SENDGUEST HEX 48 65", "[SUCCESS]Set decoder 001 serial guest message success." },
    { "TOV SET DEC 001 SENDGUEST ASCII Hello", "[SUCCESS]Set decoder 001 serial guest message success." },
    { "TOV SET ENC 001 AUDIO INPUT HDMI", "[SUCCESS]Set encoder 001 audio select HDMI." },
    { "TOV SET ENC 001 EDID COPY 001", "[SUCCESS]Copy decoder 001 edid to encoder 001." },
    { "TOV SET ENC 001 IO 1 OUT 0", "[SUCCESS]Set encoder 001 IO 1 output level 0." },
    { "TOV SET ENC 001 RELAY 1 OPEN", "[SUCCESS]Set encoder 001 Relay 1 open." },
    { "TOV SET ENC 001 LED ON 90", "[SUCCESS]Set input 001 LED 90 seconds auto off." },
    { "TOV SET ENC 001 GUEST OFF BR 9 BIT 8n1", "[SUCCESS]Set serial guest mode config done." },
    { "TOV SET ENC 001 SENDGUEST HEX 48 65", "[SUCCESS]Set encoder 001 serial guest message success." },
    { "TOV SET ENC 001 SENDGUEST ASCII Hello", "[SUCCESS]Set encoder 001 serial guest message success." },
    { "TOV SET GPIO 01 LEVEL Low", "[SUCCESS]Set GPIO 01 output level 0." },
    { "TOV SET GPIO 01 DIR OUT", "[SUCCESS]Set GPIO 01 as Out port." },
    { "TOV APPLY WALL 01 PRESET 01", "[SUCCESS]Apply preset: NULL." },
    { "EXITGUEST", "[SUCCESS]Exit guest." },
    { "TOV GET ENC 999 STATUS", "[ERROR]Encoder 999 does not exist." },
    { "TOV GET DEC 999 STATUS", "[ERROR]Decoder 999 does not exist." },
    { "TOV SET DEC 999 SWITCH 001 RS232", "[ERROR]Decoder 999 does not exist." },
    { "TOV SET ENC 999 EDID COPY 001", "[ERROR]Encoder 999 does not exist." },
    { "TOV SET GPIO 09 LEVEL Low", "[ERROR]Param range error." },
    { "TOV SET GPIO 09 DIR OUT", "[ERROR]Param range error." },
    { "TOV APPLY WALL 99 PRESET 01", "[ERROR]Video wall index range: 1~9." },
    { "TOV GET INVALID", "[ERROR]GET" .. UNKNOWN },
    { "TOV SET DEC PRESET IPMODE BAD", "[ERROR]DEC" .. UNKNOWN },
    { "TOV SET ENC PRESET IPMODE BAD", "[ERROR]ENC" .. UNKNOWN },
    { "TOV SET NETWORK TELNET BAD", "[ERROR]NETWORK" .. UNKNOWN },
    { "TOV SET RESET BAD", "[ERROR]HELP" .. UNKNOWN },
    { "TOV SET RESET NETWORK BAD", "[ERROR]HELP" .. UNKNOWN },
    { "TOV SET RESET ALL BAD", "[ERROR]HELP" .. UNKNOWN },
    { "EXITGUEST BAD", "[ERROR]Command not found." },
  }) do
    T.eq(case[1], b.ask(case[1]), framed(case[2]))
  end
  b.close()
end

T.section("Unknown input")
do
  local b = bench()
  T.eq(
    "a kind TOV GET does not know is not a decoder",
    b.ask("TOV GET XYZ 001 STATUS"),
    framed("[ERROR]GET" .. UNKNOWN)
  )
  T.eq("an unknown word after an id", b.ask("TOV SET DEC 001 BANANA"), framed("[ERROR]DEC" .. UNKNOWN))
  T.eq("nothing after an id", b.ask("TOV SET ENC 001"), framed("[ERROR]ENC" .. UNKNOWN))
  T.eq("a first word that is no command", b.ask("BANANA"), framed("[ERROR]Command not found."))
  -- Queries the reference documents and the emulator lacks: whatever they get,
  -- it is not the answer for a word TOV GET does not know.
  for _, query in ipairs({ "TOV GET GPIO 1 LEVEL", "TOV GET WALL 01 STATUS", "TOV GET SEARCH STATUS" }) do
    T.excludes(query, b.ask(query), "GET unknow param")
  end
  b.close()
end

T.section("Values a command does not list are refused")
do
  -- The reference has no reply for these. They get the one for an unknown word.
  local b = bench()
  for _, command in ipairs({
    "TOV SET DEC 001 MODE ZZ",
    "TOV SET DEC 001 OUTPUT BAD",
    "TOV SET DEC 001 OUTPUT MUTE BAD",
    "TOV SET DEC 001 OUTPUT OSD BAD",
    "TOV SET DEC 001 OUTPUT RESOLUTION 14",
    "TOV SET DEC 001 RELAY 3 OPEN",
    "TOV SET DEC 001 RELAY 1 BAD",
    "TOV SET DEC 001 IO 3 OUT 0",
    "TOV SET DEC 001 IO 1 OUT 2",
    "TOV SET DEC 001 SWITCH 001 BANANA",
    "TOV SET DEC 001 GUEST MAYBE BR 9 BIT 8n1",
    "TOV SET DEC 001 AUDIO INPUT HDMI",
    "TOV SET DEC 001 EDID COPY 001",
  }) do
    T.eq(command, b.ask(command), framed("[ERROR]DEC" .. UNKNOWN))
  end
  for _, command in ipairs({
    "TOV SET ENC 001 AUDIO INPUT BAD",
    "TOV SET ENC 001 OUTPUT OSD ON",
    "TOV SET ENC 001 SWITCH 001 VIDEO",
    "TOV SET ENC 001 MODE MX",
  }) do
    T.eq(command, b.ask(command), framed("[ERROR]ENC" .. UNKNOWN))
  end
  T.eq("and change nothing", { b.emu.decoders[1].mode, b.emu.decoders[1].mute, b.emu.decoders[1].resolution }, {
    "MX",
    false,
    0,
  })
  b.close()
end

T.section("Settings show in the status blocks")
do
  local b = bench()
  T.contains(
    "a resolution is set",
    b.ask("TOV SET DEC 001 OUTPUT RESOLUTION 08"),
    "[SUCCESS]Set decoder 001 resolution to "
  )
  local status = Protocol.parseStatus(b.lines("TOV GET STATUS"))
  T.eq("and read back from the status", status.decoders[1].resolution, 8)
  local detail = Protocol.parseEndpointStatus(Protocol.Kind.DECODER, b.lines("TOV GET DEC 001 STATUS"))[1]
  T.eq("and from the detail", detail.resolution, 8)

  T.contains("the analog audio input is selected", b.ask("TOV SET ENC 001 AUDIO INPUT ANA"), "[SUCCESS]")
  detail = Protocol.parseEndpointStatus(Protocol.Kind.ENCODER, b.lines("TOV GET ENC 001 STATUS"))[1]
  T.eq("and read back", detail.audioInput, "ANA")

  T.eq(
    "id 000 sets the mode of every decoder",
    b.ask("TOV SET DEC 000 MODE VW"),
    framed("[SUCCESS]Set decoder 000 to video wall mode.")
  )
  T.eq("each of them", { b.emu.decoders[1].mode, b.emu.decoders[2].mode }, { "VW", "VW" })
  status = Protocol.parseStatus(b.lines("TOV GET STATUS"))
  T.eq("as the status shows", { status.decoders[1].mode, status.decoders[2].mode }, { "VW", "VW" })
  b.close()
end

T.section("HELP")
do
  local b = bench()
  local help = framed(table.concat({
    "/*Help And Status Commands*/",
    "?/HELP: Print help information.",
    "TOV GET STATUS: Get all status.",
  }, "\r\n"))
  for _, command in ipairs({ "HELP", "?", "HELP BAD", "? TOV GET STATUS" }) do
    T.eq(command, b.ask(command), help)
  end
  b.close()
end

T.section("RESET asks first")
do
  local b = bench({ decoders = { [1] = { source = 2 } } })
  local function question(scope)
    return framed(
      string.format('Sure to RESET %s to default settings? Type "Yes" after next prompt to confirm...', scope)
    )
  end
  for _, case in ipairs({
    { "TOV SET RESET", "system" },
    { "TOV SET RESET NETWORK", "network config" },
    { "TOV SET RESET ALL", "system and network" },
  }) do
    T.eq(case[1], b.ask(case[1]), question(case[2]))
    T.eq(case[1] .. ": No cancels", b.ask("No"), framed("[SUCCESS]RESET process ignored."))
  end
  b.ask("TOV SET RESET")
  T.eq("any other answer cancels too", b.ask("Maybe"), framed("[ERROR]Error answer, RESET process ignored."))
  T.eq("and the question is no longer open", b.ask("No"), framed("[ERROR]Command not found."))
  b.ask("TOV SET RESET BAD")
  T.eq("trailing text asks nothing", b.ask("TOV GET INVALID"), framed("[ERROR]GET" .. UNKNOWN))

  -- The reference gives Yes no reply: it starts the reset and can end the session.
  b.ask("TOV SET RESET ALL")
  T.eq("Yes is not answered", b.ask("Yes"), "")
  T.falsy("the connection that confirmed is closed", b.client.open)
  T.eq("and the emulator keeps its state", b.emu.decoders[1].routes.video, 2)
  T.eq("with the question closed", b.ask("TOV GET INVALID", b.connect()), framed("[ERROR]GET" .. UNKNOWN))
  b.close()
end

T.section("The guest-port configuration")
do
  local b = bench()
  local function guest(kind, id)
    local detail = Protocol.parseEndpointStatus(kind, b.lines(Protocol.getEndpointStatus(kind, id)))[id]
    return { detail.guestEnabled, detail.guestBaud, detail.guestBits }
  end
  T.eq("is off at 115200 8n1 to begin with, as in the reference", guest("DEC", 1), { false, 115200, "8n1" })
  b.ask("TOV SET DEC 001 GUEST ON BR 5 BIT 7e2")
  T.eq("and reads back from the detail block once set", guest("DEC", 1), { true, 9600, "7e2" })
  T.eq("for that endpoint alone", guest("DEC", 2), { false, 115200, "8n1" })
  b.ask("TOV SET DEC 001 GUEST OFF BR 9 BIT 8n1")
  T.eq("off again", guest("DEC", 1), { false, 115200, "8n1" })
  b.ask("TOV SET ENC 000 GUEST ON BR 3 BIT 8n1")
  T.eq(
    "id 000 sets every endpoint",
    { guest("ENC", 1), guest("ENC", 2) },
    { { true, 2400, "8n1" }, { true, 2400, "8n1" } }
  )
  b.close()
end

T.section("A decoder set GUEST ON refuses an RS-232 route")
do
  -- A real controller's answer; the reference has only the success.
  local b = bench()
  b.ask("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1")
  T.eq(
    "refused",
    b.ask("TOV SET DEC 001 SWITCH 002 RS232"),
    framed("[ERROR]Decoder 001 can not change source in guest mode.")
  )
  T.eq("and the route is left alone", b.emu.decoders[1].routes.serial, 0)
  T.eq(
    "another decoder takes it",
    b.ask("TOV SET DEC 002 SWITCH 002 RS232"),
    framed("[SUCCESS]Set decoder 002 serial from encoder 002.")
  )
  T.eq(
    "id 000 is refused for the one that would not",
    b.ask("TOV SET DEC 000 SWITCH 001 RS232"),
    framed("[ERROR]Decoder 001 can not change source in guest mode.")
  )
  T.eq("with no route changed", { b.emu.decoders[1].routes.serial, b.emu.decoders[2].routes.serial }, { 0, 2 })
  T.eq(
    "the other signals still switch",
    b.ask("TOV SET DEC 001 SWITCH 002 VIDEO"),
    framed("[SUCCESS]Set decoder 001 video from encoder 002.")
  )
  -- Not seen on a controller either way.
  T.eq("and so does ALL", b.ask("TOV SET DEC 001 SWITCH 002 ALL"), framed("[SUCCESS]Set decoder 001 from encoder 002."))
  b.ask("TOV SET DEC 001 GUEST OFF BR 5 BIT 8n1")
  T.eq(
    "GUEST OFF gives the route back",
    b.ask("TOV SET DEC 001 SWITCH 001 RS232"),
    framed("[SUCCESS]Set decoder 001 serial from encoder 001.")
  )
  T.eq("for real", b.emu.decoders[1].routes.serial, 1)
  b.close()
end

T.section("SENDGUEST")
do
  local b = bench()
  b.ask("TOV SET DEC 001 SENDGUEST HEX 48 65 0d")
  b.ask("TOV SET ENC 002 SENDGUEST ASCII Hello there")
  T.eq("hex bytes reach the port", b.emu.serialSends[1], { kind = "DEC", id = 1, data = "He\r" })
  T.eq("and text as it was typed", b.emu.serialSends[2], { kind = "ENC", id = 2, data = "Hello there" })

  -- Firmware older than 1.10.03, as a real controller answered.
  b.emu.sendGuest = "reject"
  T.eq("hex refused", b.ask("TOV SET DEC 001 SENDGUEST HEX 48 65"), framed("[ERROR]DEC" .. UNKNOWN))
  T.eq("text refused", b.ask("TOV SET ENC 001 SENDGUEST ASCII Hello"), framed("[ERROR]ENC" .. UNKNOWN))
  T.eq("and nothing reaches a port", #b.emu.serialSends, 2)
  T.eq(
    "the port can still be configured",
    b.ask("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1"),
    framed("[SUCCESS]Set serial guest mode config done.")
  )
  b.close()
end

T.section("Guest mode on the one command line")
do
  local b = bench()
  local other = b.connect()
  T.eq("entering it prints nothing", b.ask("TOV SET DEC 001 GUEST"), "")
  T.truthy("the command line is in guest mode", b.emu.console.guest)
  T.eq("another client's commands are not executed", b.ask("TOV GET INVALID", other), "")
  T.eq("they go out of the port", b.emu.serialSends[#b.emu.serialSends], {
    kind = "DEC",
    id = 1,
    data = "TOV GET INVALID\r",
    guest = true,
  })
  b.client:Close()
  T.truthy("and closing the connection that asked does not end it", b.emu.console.guest)
  T.eq("EXITGUEST from anyone does", b.ask("EXITGUEST", other), framed("[SUCCESS]Exit guest.") .. PROMPT)
  T.falsy("the command line is back", b.emu.console.guest)
  b.close()
end

T.section("Guest mode that belongs to the client that asked for it")
do
  -- What the reference describes.
  local b = bench({ guestScope = "session" })
  local other = b.connect()
  T.eq("entering it prints nothing", b.ask("TOV SET DEC 001 GUEST"), "")
  T.falsy("the command line is not in guest mode", b.emu.console.guest)
  T.eq("another client keeps the command line", b.ask("TOV GET INVALID", other), framed("[ERROR]GET" .. UNKNOWN))
  T.eq("which the client in guest mode does not read", b.client.received, "")
  T.eq("what that client sends is not executed", b.ask("TOV SET DEC 001 OUTPUT OFF"), "")
  T.eq("it goes out of the port", b.emu.serialSends[#b.emu.serialSends], {
    kind = "DEC",
    id = 1,
    data = "TOV SET DEC 001 OUTPUT OFF\r",
    guest = true,
  })
  T.eq("the output stayed on", b.emu.decoders[1].output, true)
  T.eq("EXITGUEST from that client ends it", b.ask("EXITGUEST"), framed("[SUCCESS]Exit guest.") .. PROMPT)
  T.eq("and its commands are executed again", b.ask("TOV GET INVALID"), framed("[ERROR]GET" .. UNKNOWN))

  b.ask("TOV SET DEC 001 GUEST")
  local sends = #b.emu.serialSends
  b.client:Close()
  local third = b.connect()
  T.eq("closing its connection ends it too", b.ask("TOV GET INVALID", third), framed("[ERROR]GET" .. UNKNOWN))
  T.eq("with nothing more out of the port", #b.emu.serialSends, sends)
  b.close()

  -- Where guest mode reads whole lines, each client's is its own.
  b = bench({ guestScope = "session", exitMatch = "line" })
  other = b.connect()
  b.ask("TOV SET DEC 001 GUEST")
  b.ask("TOV SET DEC 002 GUEST", other)
  b.send("EXIT")
  T.eq("the rest of EXITGUEST from another client does not end its guest mode", b.send("GUEST\r", other), "")
  T.eq("it goes out of that client's port", b.emu.serialSends, {
    { kind = "DEC", id = 2, data = "GUEST\r", guest = true },
  })
  T.eq("from the client that began the line it ends its own", b.send("GUEST\r"), framed("[SUCCESS]Exit guest."))
  T.truthy("and not the other's", other.guest)
  b.send("EXIT", other)
  other:Close()
  third = b.connect()
  b.ask("TOV SET DEC 002 GUEST", third)
  T.eq("a line a closed connection left unfinished is gone with it", b.send("GUEST\r", third), "")
  T.eq("so what the next client types reaches the port", b.emu.serialSends[2], {
    kind = "DEC",
    id = 2,
    data = "GUEST\r",
    guest = true,
  })
  b.close()
end

T.finish()
