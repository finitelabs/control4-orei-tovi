-- Pins the in-process ToVi emulator (tovi_fixtures.lua) to what an X4UH-CB on
-- firmware 1.10.03 does, so the driver tests run against what a controller prints:
--   * its blocks, byte for byte against the ones in fixtures/hardware (each the
--     bytes a controller sent from a block's opening rule to the CR LF after its
--     closing one, with addresses and names replaced), in a controller's framing;
--   * the greeting, the echo, a bare CR, CR LF, and the framing of a one-line
--     reply and of a block;
--   * every error and success a controller was seen to print, word for word;
--   * EXITGUEST at a normal prompt, guest mode from entry to exit, and one
--     command line shared by connections that each type their own line;
--   * what a controller on firmware 1.10.01 answered that no 1.10.03 controller
--     was asked, and that firmware's own wording where it differs.
-- What a controller was not asked is pinned to the vendor API reference, as
-- before: its examples, its replies, HELP's fallback, and the RESET questions.
-- So are the options a test can turn: what the reference describes and a
-- controller does differently, what older firmware did, and timing.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_emulator.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local
local Protocol = require("tovi.protocol")

local PROMPT = "X4UH-CB> "
local RULE = string.rep("=", 64)
local UNKNOWN = ' unknow param. Type "HELP" for more reference.'
local OPTIONS = "\255\251\3\255\251\1\255\254\1\255\253\0"
local GREETING = "\r\n"
  .. RULE
  .. "\r\nWelcome To X4UH-CB Terminal Control System\r\nFW Version: 1.10.03\r\n"
  .. 'Type "HELP" For More Information\r\n'
  .. RULE
  .. "\r\nX4UH-CB> "
local EXITED = "\r\n[SUCCESS]Exit guest.\r\n"
local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "."

--- A block a controller printed, byte for byte.
local function hardware(name)
  local file = assert(io.open(HERE .. "/fixtures/hardware/" .. name, "rb"))
  local text = file:read("*a")
  file:close()
  return text
end

--- A reference example as a controller sends it: every line ends CR LF.
local function reference(name)
  local file = assert(io.open(HERE .. "/fixtures/" .. name, "r"))
  local text = file:read("*a")
  file:close()
  return (text:gsub("\r?\n", "\r\n"))
end

--- What the command line prints for a one-line reply: the echo, the reply, an
--- empty line, the prompt.
local function line(command, reply)
  return command .. "\r\n" .. reply .. "\r\n\r\n" .. PROMPT
end

--- And for a block: the echo, an empty line, the block, an empty line, the prompt.
local function block(command, text)
  return command .. "\r\n\r\n" .. text .. "\r\n" .. PROMPT
end

--- An emulator with one client connected to it.
--- @param opts table|nil Emulator options.
--- @return table bench { emu, client, connect = fn, type = fn, send = fn, ask = fn, reads = fn, lines = fn, close = fn }
local function bench(opts)
  local emu = Fixtures.emulator(opts)
  local net = Fixtures.network(emu)
  local b = { emu = emu, net = net }

  --- Connects another client; `received` collects what it is sent, and `got` each read.
  function b.connect()
    local client = net.connect()
    client.received, client.got = "", {}
    client:OnRead(function(_, text)
      client.received = client.received .. text
      client.got[#client.got + 1] = text
    end)
    Local.advance(20)
    return client
  end

  --- Writes bytes, keeping what the client has been sent so far.
  function b.type(bytes, client)
    client = client or b.client
    client:Write(bytes)
    Local.advance(20)
    return client.received
  end

  --- Writes bytes and returns what the client is sent in answer.
  function b.send(bytes, client)
    client = client or b.client
    client.received, client.got = "", {}
    return b.type(bytes, client)
  end

  --- Sends one command line and returns what the client is sent in answer.
  function b.ask(command, client)
    return b.send(command .. "\r", client)
  end

  --- The same, as the reads it arrives in.
  function b.reads(bytes, client)
    b.send(bytes, client)
    return (client or b.client).got
  end

  --- The same, as the lines a session hands to the driver's parsers.
  function b.lines(command)
    local text = b.ask(command):gsub("\r\n", "\n"):gsub("\r", "\n")
    local lines = {}
    for one in text:gmatch("(.-)\n") do
      lines[#lines + 1] = one
    end
    return lines
  end

  function b.close()
    net.restore()
  end

  b.client = b.connect()
  return b
end

--- The six sources of a decoder's >>Fix or >>Sel row.
local function sources(video, audio, ir, serial, usb, cec)
  return { video = video, audio = audio, ir = ir, serial = serial, usb = usb, cec = cec }
end

--- The system that printed the blocks in fixtures/hardware.
local function installed()
  local function endpoint(model, name, host, mac, more)
    local e = {
      type = model,
      name = name,
      version = "1.10.01",
      edid = "DF020",
      ip = "192.168.20." .. host,
      gateway = "192.168.20.1",
      mask = "255.255.255.0",
      ipMode = "DHCP",
      mac = "6C:DF:FB:00:00:" .. mac,
    }
    for key, value in pairs(more or {}) do
      e[key] = value
    end
    return e
  end
  local function guestOn()
    return { enabled = true, baudIndex = 5, bits = "8n1" }
  end
  return {
    encoders = {
      endpoint("X4UH-KVM-ETX", "Source Player 01", 23, "03"),
      endpoint("X4UH-KVM-ETX", "Media Server 002", 32, "04", { sac = "Off" }),
      endpoint("X4UH-KVM-ETX", "Encoder 003", 115, "05"),
    },
    decoders = {
      endpoint("X4UH-KVM-ERX", "Main Screen", 172, "06", {
        hdmi = false,
        output = false,
        sac = "Off",
        source = 1,
        fixed = sources(1, 1, 0, 1, 1, 0),
        routes = sources(1, 1, 1, 1, 1, 1),
      }),
      -- Its From column read 000 in every status block, and its detail block
      -- 003 in both rows every time.
      endpoint("X4UH-KVM-ERX", "Zone 2", 175, "07", {
        output = false,
        guest = guestOn(),
        fixed = sources(3, 3, 0, 0, 3, 0),
        routes = sources(3, 3, 0, 0, 3, 0),
      }),
      -- Its From column read 002, and its IR, RS-232 and CEC, which had no pin,
      -- 000: they did not follow the whole route.
      endpoint("X4UH-KVM-ERX", "Zone 3", 176, "08", {
        guest = guestOn(),
        source = 2,
        fixed = sources(2, 2, 0, 0, 2, 0),
        routes = sources(2, 2, 0, 0, 2, 0),
      }),
    },
    lan = {
      {
        name = "01_POE",
        dhcp = true,
        ip = "192.168.20.31",
        gateway = "192.168.20.1",
        mask = "255.255.255.0",
        static = { ip = "192.168.20.2", gateway = "192.168.20.1", mask = "255.255.255.0" },
      },
      {
        name = "02_CTRL",
        dhcp = true,
        ip = "192.168.10.20",
        gateway = "192.168.10.1",
        mask = "255.255.255.0",
        static = { ip = "192.168.6.100", gateway = "192.168.6.1", mask = "255.255.255.0" },
      },
    },
    macs = { "6C:DF:FB:00:00:01", "6C:DF:FB:00:00:02" },
    hostname = "controller-00001.local",
    searchOrder = { ENC = { 3, 1, 2 }, DEC = { 2, 3, 1 } },
  }
end

T.section("The blocks are a controller's, byte for byte")
do
  local b = bench(installed())
  local emu = b.emu
  -- The blocks were printed minutes apart. Two encoders' signals and one
  -- decoder's Video column changed between them, and no route did.
  emu.encoders[3].signal = false
  local status = b.ask("TOV GET STATUS")
  T.eq("TOV GET STATUS", status, block("TOV GET STATUS", hardware("get_status.txt")))
  T.eq(
    "TOV GET ENC 001 STATUS",
    b.ask("TOV GET ENC 001 STATUS"),
    block("TOV GET ENC 001 STATUS", hardware("get_enc_001_status.txt"))
  )
  T.eq(
    "TOV GET DEC 003 STATUS",
    b.ask("TOV GET DEC 003 STATUS"),
    block("TOV GET DEC 003 STATUS", hardware("get_dec_003_status.txt"))
  )
  T.eq(
    "an id needs no zero padding",
    b.ask("TOV GET DEC 3 STATUS"),
    block("TOV GET DEC 3 STATUS", hardware("get_dec_003_status.txt"))
  )

  emu.decoders[3].output = false
  local every = b.ask("TOV GET DEC 0 STATUS")
  T.eq(
    "TOV GET DEC 0 STATUS holds every decoder",
    every,
    block("TOV GET DEC 0 STATUS", hardware("get_dec_000_status.txt"))
  )
  T.contains("a decoder whose From column reads 000", status, "\r\n002     X4UH-KVM-ERX    000     192.168.020.175  ")
  T.contains(
    "has a video source in both rows of its detail block",
    every,
    "Zone 2\r\n"
      .. "    >>Fix    Vid /Aud /IR  /Ser /USB /CEC   MCast Video Mute\r\n"
      .. "             003 /003 /000 /000 /003 /000   On    Off   Off\r\n"
      .. "    >>Sel    Vid /Aud /IR  /Ser /USB /CEC \r\n"
      .. "             003 /003 /000 /000 /003 /000 \r\n"
  )
  emu.encoders[2].signal, emu.encoders[3].signal = false, true
  T.eq(
    "TOV GET ENC 000 STATUS holds every encoder",
    b.ask("TOV GET ENC 000 STATUS"),
    block("TOV GET ENC 000 STATUS", hardware("get_enc_000_status.txt"))
  )

  T.eq(
    "TOV GET GPIO 1 STATUS",
    b.ask("TOV GET GPIO 1 STATUS"),
    block("TOV GET GPIO 1 STATUS", hardware("get_gpio_1_status.txt"))
  )
  T.eq(
    "TOV GET SEARCH STATUS has no empty line in front of it",
    b.ask("TOV GET SEARCH STATUS"),
    "TOV GET SEARCH STATUS\r\n" .. hardware("get_search_status.txt") .. "\r\n" .. PROMPT
  )
  T.eq(
    "TOV GET WALL 01 STATUS",
    b.ask("TOV GET WALL 01 STATUS"),
    block("TOV GET WALL 01 STATUS", hardware("get_wall_01_status.txt"))
  )
  T.eq("HELP", b.ask("HELP"), block("HELP", hardware("help.txt")))
  T.eq("?", b.ask("?"), block("?", hardware("help.txt")))

  T.contains("a bare LF ends the line under the baud row", hardware("get_status.txt"), "57600 \r\n\nENC")
  T.contains("and the one under the search title", hardware("get_search_status.txt"), "Result Info\r\n\n==New Encoder")
  b.close()
end

T.section("The reference's examples, as a controller prints them")
do
  local b = bench({
    encoders = { [2] = { name = "TX4-1660 IN0058", signal = false }, [4] = { signal = false } },
    decoders = { [3] = { name = "RX3-IN0058", source = 1 }, [5] = { source = 1, hdmi = false } },
    searchOrder = { ENC = { 4, 2 } },
  })
  b.emu.encoders[2].mac = "6C:DF:FB:05:96:54"
  b.emu.encoders[4].mac = "18:66:96:00:F3:35"
  b.emu.decoders[3].mac = "6C:DF:FB:09:80:B5"
  b.emu.decoders[5].mac = "6C:DF:FB:00:F3:37"
  -- A document does not show that two of a block's lines end in a bare LF.
  local status = reference("get_status.txt"):gsub("57600 \r\n\r\n", "57600 \r\n\n")
  local search = reference("get_search_status.txt"):gsub("Result Info\r\n\r\n", "Result Info\r\n\n")
  T.eq("TOV GET STATUS", b.ask("TOV GET STATUS"), block("TOV GET STATUS", status))
  T.eq("which ignores trailing text", b.ask("TOV GET STATUS BAD"), block("TOV GET STATUS BAD", status))
  T.eq(
    "TOV GET ENC 002 STATUS",
    b.ask("TOV GET ENC 002 STATUS"),
    block("TOV GET ENC 002 STATUS", reference("get_enc_002_status.txt"))
  )
  T.eq(
    "TOV GET DEC 003 STATUS",
    b.ask("TOV GET DEC 003 STATUS"),
    block("TOV GET DEC 003 STATUS", reference("get_dec_003_status.txt"))
  )
  T.eq(
    "TOV GET SEARCH STATUS",
    b.ask("TOV GET SEARCH STATUS"),
    "TOV GET SEARCH STATUS\r\n" .. search .. "\r\n" .. PROMPT
  )
  T.eq("its GPIO block is a controller's", reference("get_gpio_status.txt"), hardware("get_gpio_1_status.txt"))
  b.close()
end

T.section("An echo, a reply, an empty line, and the prompt")
do
  local b = bench()
  local level = "[SUCCESS]Get GPIO 01 real input level 1."
  T.eq(
    "after a success",
    b.ask("TOV GET GPIO 1 LEVEL"),
    "TOV GET GPIO 1 LEVEL\r\n[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\nX4UH-CB> "
  )
  T.eq(
    "after an error",
    b.ask("TOV GET DEC 999 STATUS"),
    "TOV GET DEC 999 STATUS\r\n[ERROR]Decoder 999 does not exist.\r\n\r\nX4UH-CB> "
  )
  T.eq("a bare CR is answered CR LF and the prompt", b.ask(""), "\r\nX4UH-CB> ")
  T.eq("CR LF runs a command once", b.send("TOV GET GPIO 1 LEVEL\r\n"), line("TOV GET GPIO 1 LEVEL", level))
  T.eq("and leaves nothing for the next", b.ask("TOV GET GPIO 1 LEVEL"), line("TOV GET GPIO 1 LEVEL", level))
  T.eq("a LF alone is neither echoed nor run", b.send("\n"), "")
  T.eq("keywords are read in any letter case", b.ask("tov get gpio 1 level"), line("tov get gpio 1 level", level))
  local status = b.ask("TOV GET STATUS")
  local opening = "TOV GET STATUS\r\n\r\n" .. RULE .. "\r\n"
  local closing = RULE .. "\r\n\r\n" .. PROMPT
  T.eq("an empty line between the echo and a block", status:sub(1, #opening), opening)
  T.eq("and one between the block and the prompt", status:sub(-#closing), closing)

  -- The one session the reference shows as captured has no empty line there.
  b.emu.blankBeforePrompt = false
  T.eq(
    "the prompt straight after a reply",
    b.ask("TOV GET GPIO 1 LEVEL"),
    "TOV GET GPIO 1 LEVEL\r\n" .. level .. "\r\n" .. PROMPT
  )
  T.eq("leaves a block as it was", b.ask("TOV GET STATUS"), status)
  T.eq("and a bare CR too", b.ask(""), "\r\n" .. PROMPT)
  b.close()
end

T.section("What a connection is greeted with")
do
  local b = bench()
  T.eq("four Telnet option requests, five lines and the prompt", b.client.received, OPTIONS .. GREETING)
  T.eq("in one read", #b.client.got, 1)
  b.close()

  b = bench({ banner = "prompt" })
  T.eq("the prompt alone", b.client.received, PROMPT)
  b.close()
  b = bench({ banner = false })
  T.eq("or nothing", b.client.received, "")
  T.eq("on a command line that works all the same", b.ask(""), "\r\n" .. PROMPT)
  b.close()

  b = bench({ bannerDelayMs = 250 })
  T.eq("a greeting that takes 250 ms has not come after 20", b.client.received, "")
  T.eq("and nothing sent meanwhile is answered ahead of it", b.ask(""), "")
  Local.advance(250)
  T.eq("but behind it", b.client.received, OPTIONS .. GREETING .. "\r\n" .. PROMPT)
  b.close()
end

T.section("What is typed is echoed, to every connection")
do
  local b = bench()
  local other = b.connect()
  other.received = ""
  local answer = b.ask("TOV GET GPIO 1 LEVEL")
  T.eq("another connection reads the echo and the reply too", other.received, answer)
  T.eq("a line is echoed as it is typed, before its CR", b.send("TOV GET GP"), "TOV GET GP")
  T.eq(
    "and the CR as CR LF, with the reply behind it",
    b.send("IO 1 LEVEL\r"),
    "IO 1 LEVEL\r\n[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\nX4UH-CB> "
  )
  T.eq("in one read by default", b.reads("TOV GET GPIO 1 LEVEL\r"), { answer })
  b.close()

  -- The reference shows no echo.
  b = bench({ echo = false })
  T.eq(
    "none: a reply, an empty line, and the prompt",
    b.ask("TOV GET GPIO 1 LEVEL"),
    "[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\n" .. PROMPT
  )
  T.eq("the prompt alone for a bare CR", b.ask(""), PROMPT)
  T.eq("nothing for half a line", b.send("TOV GET GP"), "")
  b.send("IO 1 LEVEL\r")
  local status = b.ask("TOV GET STATUS")
  T.eq("and a block with nothing in front of it", status:sub(1, #RULE + 2), RULE .. "\r\n")
  T.eq("and an empty line after it", status:sub(-(#RULE + 4 + #PROMPT)), RULE .. "\r\n\r\n" .. PROMPT)
  b.close()

  -- As a controller's arrives: the start of the line in pieces, the rest with the reply.
  b = bench(installed())
  b.emu.echo = "fragments"
  T.eq("in pieces", b.reads("TOV GET DEC 003 STATUS\r"), {
    "TOV GE",
    "T",
    " DE",
    "C 003 STATUS\r\n\r\n" .. hardware("get_dec_003_status.txt") .. "\r\n" .. PROMPT,
  })
  T.eq("a bare CR's has nothing to split", b.reads("\r"), { "\r\n" .. PROMPT })
  T.eq("nor has a short line's", b.reads("FOO\r"), { "FOO\r\n[ERROR]Command not found.\r\n\r\nX4UH-CB> " })
  T.eq("half a line comes in pieces too", b.reads("TOV GET GP"), { "TOV GE", "T", " GP" })
  b.close()
end

T.section("Each connection types its own line")
do
  local b = bench()
  local a, other = b.client, b.connect()
  T.eq("half a line on one connection", b.send("TOV GET GP", a), "TOV GET GP")
  a.received = ""
  T.eq("is not joined to what another types", b.send("IO 1 LEVEL", other), "IO 1 LEVEL")
  T.eq("whose line is run by itself", b.send("\r", other), "\r\n[ERROR]Command not found.\r\n\r\nX4UH-CB> ")
  T.eq(
    "and the first is finished later, having read all of that",
    b.type("\r", a),
    "IO 1 LEVEL\r\n[ERROR]Command not found.\r\n\r\nX4UH-CB> "
      .. '\r\n[ERROR]Unknown parameter. Type "HELP" for more reference.\r\n\r\nX4UH-CB> '
  )
  T.eq("commands run one after another", { b.emu.log[#b.emu.log - 1], b.emu.log[#b.emu.log] }, {
    "IO 1 LEVEL",
    "TOV GET GP",
  })
  a:Close()
  local third = b.connect()
  b.send("TOV GET GP", third)
  third:Close()
  T.eq(
    "half a line dies with its connection",
    b.ask("TOV GET GPIO 1 LEVEL", other),
    line("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1.")
  )
  b.close()
end

T.section("Errors, word for word")
do
  local b = bench({
    encoders = { [1] = {}, [2] = {}, [3] = {} },
    decoders = { [1] = {}, [2] = {}, [3] = { guest = { enabled = true, baudIndex = 5, bits = "8n1" } } },
  })
  local notFound = "[ERROR]Command not found."
  local parameter = '[ERROR]Unknown parameter. Type "HELP" for more reference.'
  for _, case in ipairs({
    { "FOO", notFound },
    { "TOV", notFound },
    { "TOV FOO", notFound },
    { "IO 1 LEVEL", notFound },
    { "TOV GET INVALID", parameter },
    { "TOV GET GP", parameter },
    { "TOV SET DEC 003 FOO", "[ERROR]DEC" .. UNKNOWN },
    { "TOV SET DEC 003 SWITCH 002 FOO", "[ERROR]DEC" .. UNKNOWN },
    { "TOV SET DEC 003 OUTPUT FOO", "[ERROR]DEC" .. UNKNOWN },
    { "TOV GET DEC ABC STATUS", "[ERROR]DEC" .. UNKNOWN },
    { "TOV GET ENC ABC STATUS", "[ERROR]ENC" .. UNKNOWN },
    { "TOV GET DEC 999 STATUS", "[ERROR]Decoder 999 does not exist." },
    { "TOV GET DEC 763 STATUS", "[ERROR]Decoder 763 does not exist." },
    { "TOV SET DEC 999 SWITCH 001 ALL", "[ERROR]Decoder 999 does not exist." },
    { "TOV SET DEC 999 GUEST", "[ERROR]Decoder 999 does not exist." },
    { "TOV SET DEC 003 SWITCH 999 VIDEO", "[ERROR]Encoder 999 does not exist." },
    { "TOV SET DEC 003 SWITCH 002 RS232", "[ERROR]Decoder 003 can not change source in guest mode." },
    {
      "TOV SET ENC 001 GUEST",
      '[ERROR]Enable encoder 001 serial guest mode first by "SET ENC [enc] GUEST ON BR [br] BIT [bit]".',
    },
  }) do
    T.eq(case[1], b.ask(case[1]), line(case[1], case[2]))
  end
  T.eq(
    "as a controller sent one",
    b.ask("TOV GET INVALID"),
    'TOV GET INVALID\r\n[ERROR]Unknown parameter. Type "HELP" for more reference.\r\n\r\nX4UH-CB> '
  )
  T.eq("none of them changed a route", b.emu.decoders[3].routes, sources(0, 0, 0, 0, 0, 0))
  T.falsy("or put the command line in guest mode", b.emu.console.guest)
  b.close()
end

T.section("Successes, word for word")
do
  local b = bench({
    encoders = { [1] = {}, [2] = {}, [3] = {} },
    decoders = { [1] = {}, [2] = {}, [3] = {} },
  })
  for _, case in ipairs({
    { "TOV SET DEC 003 SWITCH 002 VIDEO", "[SUCCESS]Set decoder 003 video from encoder 002." },
    { "TOV SET DEC 003 SWITCH 002 AUDIO", "[SUCCESS]Set decoder 003 audio from encoder 002." },
    { "TOV SET DEC 003 SWITCH 002 USB", "[SUCCESS]Set decoder 003 USB from encoder 002." },
    { "TOV SET DEC 003 SWITCH 000 IR", "[SUCCESS]Set decoder 003 unlocking IR signals." },
    { "TOV SET DEC 003 SWITCH 000 CEC", "[SUCCESS]Set decoder 003 unlocking CEC signals." },
    { "TOV SET DEC 003 GUEST ON BR 5 BIT 8n1", "[SUCCESS]Set serial guest mode config done." },
    { "TOV SET DEC 003 SWITCH 000 RS232", "[SUCCESS]Set decoder 003 unlocking RS232 signals." },
    { "TOV SET DEC 002 SWITCH 001 ALL", "[SUCCESS]Set decoder 002 from encoder 001." },
    { "TOV SET DEC 002 SWITCH 001 IR", "[SUCCESS]Set decoder 002 IR from encoder 001." },
    { "TOV SET DEC 002 SWITCH 001 RS232", "[SUCCESS]Set decoder 002 RS232 from encoder 001." },
    { "TOV SET DEC 002 SWITCH 001 CEC", "[SUCCESS]Set decoder 002 CEC from encoder 001." },
    { "TOV SET DEC 002 SWITCH 000 VIDEO", "[SUCCESS]Set decoder 002 unlocking video signals." },
    { "TOV SET DEC 002 SWITCH 000 AUDIO", "[SUCCESS]Set decoder 002 unlocking audio signals." },
    { "TOV SET DEC 002 SWITCH 000 USB", "[SUCCESS]Set decoder 002 unlocking USB signals." },
    { "TOV SET DEC 002 SWITCH 000 ALL", "[SUCCESS]Set decoder 002 VARSUC unselect encoder." },
    { "TOV SET DEC 003 OUTPUT OFF", "[SUCCESS]Set decoder 003 output off." },
    { "TOV SET DEC 003 OUTPUT MUTE OFF", "[SUCCESS]Set decoder 003 output mute off." },
    {
      "TOV SET DEC 003 SENDGUEST HEX 6B 61 20 30 31 20 66 66 0D",
      "[SUCCESS]Set decoder 003 serial guest message success.",
    },
    { "TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1." },
  }) do
    T.eq(case[1], b.ask(case[1]), line(case[1], case[2]))
  end
  T.eq(
    "as a controller sent one",
    b.ask("TOV SET DEC 003 SWITCH 002 USB"),
    "TOV SET DEC 003 SWITCH 002 USB\r\n[SUCCESS]Set decoder 003 USB from encoder 002.\r\n\r\nX4UH-CB> "
  )
  T.eq("the routes were made", b.emu.decoders[3].routes, sources(2, 2, 0, 0, 2, 0))
  T.eq("and the bytes left the port", b.emu.serialSends[1], { kind = "DEC", id = 3, data = "ka 01 ff\r" })
  local detail = Protocol.parseEndpointStatus("DEC", b.lines("TOV GET DEC 003 STATUS"))[3]
  T.eq("the guest configuration shows in the detail block", { detail.guestEnabled, detail.guestBaud }, { true, 9600 })
  T.contains("as On  /5 /8n1", b.ask("TOV GET DEC 003 STATUS"), "      ARC    4     On  /5 /8n1\r\n")
  T.contains("where an untouched port reads Off /9 /8n1", b.ask("TOV GET DEC 001 STATUS"), "4     Off /9 /8n1\r\n")
  b.close()
end

T.section("Replies no controller was asked for, as the reference gives them")
do
  local b = bench()
  for _, case in ipairs({
    { "TOV SET DEC 001 OUTPUT OSD OFF", "[SUCCESS]Hide OSD on decoder 001." },
    { "TOV SET DEC 001 OUTPUT RESOLUTION 00", "[SUCCESS]Set decoder 001 resolution to Bypass." },
    { "TOV SET DEC 001 MODE MX", "[SUCCESS]Set decoder 001 to matrix mode." },
    { "TOV SET DEC 001 IO 1 OUT 0", "[SUCCESS]Set decoder 001 IO 1 output level 0." },
    { "TOV SET DEC 001 IO 2 OUT 0", "[SUCCESS]Set decoder 001 IO 2 output level 0." },
    { "TOV SET DEC 001 RELAY 1 OPEN", "[SUCCESS]Set decoder 001 Relay 1 open." },
    { "TOV SET DEC 001 RELAY 2 OPEN", "[SUCCESS]Set decoder 001 Relay 2 open." },
    { "TOV SET DEC 001 CEC SEND 40 04", "[SUCCESS]Send CEC data to decoder 001 done." },
    { "TOV SET DEC 001 IR SEND 0000 0000", "[SUCCESS]Send IR data to decoder 001 done." },
    { "TOV SET DEC 001 REBOOT", "[SUCCESS]Set decoder 001 reboot and apply all the new config." },
    { "TOV SET DEC 001 GUEST OFF BR 9 BIT 8n1", "[SUCCESS]Set serial guest mode config done." },
    { "TOV SET ENC 001 EDID COPY 001", "[SUCCESS]Copy decoder 001 edid to encoder 001." },
    { "TOV SET ENC 001 IO 1 OUT 0", "[SUCCESS]Set encoder 001 IO 1 output level 0." },
    { "TOV SET ENC 001 RELAY 1 OPEN", "[SUCCESS]Set encoder 001 Relay 1 open." },
    { "TOV SET ENC 001 GUEST OFF BR 9 BIT 8n1", "[SUCCESS]Set serial guest mode config done." },
    { "TOV SET GPIO 01 LEVEL Low", "[SUCCESS]Set GPIO 01 output level 0." },
    { "TOV GET ENC 999 STATUS", "[ERROR]Encoder 999 does not exist." },
    { "TOV SET DEC 999 SWITCH 001 RS232", "[ERROR]Decoder 999 does not exist." },
    { "TOV SET ENC 999 EDID COPY 001", "[ERROR]Encoder 999 does not exist." },
    { "TOV SET GPIO 09 LEVEL Low", "[ERROR]Param range error." },
    { "TOV SET GPIO 09 DIR OUT", "[ERROR]Param range error." },
    { "TOV GET GPIO 9 LEVEL", "[ERROR]Param range error." },
    { "TOV APPLY WALL 99 PRESET 01", "[ERROR]Video wall index range: 1~9." },
    { "TOV GET WALL 99 STATUS", "[ERROR]Video wall index range: 1~9." },
    { "TOV SET DEC PRESET IPMODE BAD", "[ERROR]DEC" .. UNKNOWN },
    { "TOV SET ENC PRESET IPMODE BAD", "[ERROR]ENC" .. UNKNOWN },
    { "TOV SET NETWORK TELNET BAD", "[ERROR]NETWORK" .. UNKNOWN },
    { "TOV SET RESET BAD", "[ERROR]HELP" .. UNKNOWN },
    { "TOV SET RESET NETWORK BAD", "[ERROR]HELP" .. UNKNOWN },
    { "TOV SET RESET ALL BAD", "[ERROR]HELP" .. UNKNOWN },
    {
      "TOV SET DEC 001 GUEST",
      '[ERROR]Enable decoder 001 serial guest mode first by "SET DEC [dec] ON GUEST BR [br] BIT [bit]".',
    },
  }) do
    T.eq(case[1], b.ask(case[1]), line(case[1], case[2]))
  end
  b.close()
end

T.section("Replies as the reference words them")
do
  local b = bench({ wording = "reference" })
  T.eq("a word TOV GET does not know", b.ask("TOV GET INVALID"), line("TOV GET INVALID", "[ERROR]GET" .. UNKNOWN))
  for _, case in ipairs({
    { "TOV SET DEC 001 SWITCH 001 USB", "[SUCCESS]Set decoder 001 usb from encoder 001." },
    { "TOV SET DEC 001 SWITCH 001 IR", "[SUCCESS]Set decoder 001 ir from encoder 001." },
    { "TOV SET DEC 001 SWITCH 001 RS232", "[SUCCESS]Set decoder 001 serial from encoder 001." },
    { "TOV SET DEC 001 SWITCH 001 CEC", "[SUCCESS]Set decoder 001 cec from encoder 001." },
    { "TOV SET DEC 001 SWITCH 000 VIDEO", "[SUCCESS]Set decoder 001 video from encoder 000." },
    { "TOV SET DEC 001 SWITCH 000 ALL", "[SUCCESS]Set decoder 001 from encoder 000." },
  }) do
    T.eq(case[1], b.ask(case[1]), line(case[1], case[2]))
  end
  b.close()
end

T.section("Unknown input")
do
  local b = bench()
  T.eq(
    "a kind TOV GET does not know is not a decoder",
    b.ask("TOV GET XYZ 001 STATUS"),
    line("TOV GET XYZ 001 STATUS", '[ERROR]Unknown parameter. Type "HELP" for more reference.')
  )
  T.eq(
    "an unknown word after an id",
    b.ask("TOV SET DEC 001 BANANA"),
    line("TOV SET DEC 001 BANANA", "[ERROR]DEC" .. UNKNOWN)
  )
  T.eq("nothing after an id", b.ask("TOV SET ENC 001"), line("TOV SET ENC 001", "[ERROR]ENC" .. UNKNOWN))
  T.eq(
    "a status query without its last word",
    b.ask("TOV GET DEC 001"),
    line("TOV GET DEC 001", "[ERROR]DEC" .. UNKNOWN)
  )
  T.eq("a first word that is no command", b.ask("BANANA"), line("BANANA", "[ERROR]Command not found."))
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
    "TOV SET DEC 001 RELAY 1 BAD",
    "TOV SET DEC 001 IO 1 OUT 2",
    "TOV SET DEC 001 SWITCH 001 BANANA",
    "TOV SET DEC 001 GUEST MAYBE BR 9 BIT 8n1",
    "TOV SET DEC 001 AUDIO INPUT HDMI",
    "TOV SET DEC 001 EDID COPY 001",
  }) do
    T.eq(command, b.ask(command), line(command, "[ERROR]DEC" .. UNKNOWN))
  end
  for _, command in ipairs({
    "TOV SET ENC 001 AUDIO INPUT BAD",
    "TOV SET ENC 001 OUTPUT OSD ON",
    "TOV SET ENC 001 SWITCH 001 VIDEO",
    "TOV SET ENC 001 MODE MX",
  }) do
    T.eq(command, b.ask(command), line(command, "[ERROR]ENC" .. UNKNOWN))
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
  local b = bench({ decoders = { [1] = { wall = 1 }, [2] = { wall = 1 } } })
  T.contains(
    "a resolution is set",
    b.ask("TOV SET DEC 001 OUTPUT RESOLUTION 08"),
    "[SUCCESS]Set decoder 001 resolution to "
  )
  local status = Protocol.parseStatus(b.lines("TOV GET STATUS"))
  T.eq("but the status shows the old one at first", status.decoders[1].resolution, 0)
  Local.advance(1000)
  status = Protocol.parseStatus(b.lines("TOV GET STATUS"))
  T.eq("and the new one a second later", status.decoders[1].resolution, 8)
  local detail = Protocol.parseEndpointStatus(Protocol.Kind.DECODER, b.lines("TOV GET DEC 001 STATUS"))[1]
  T.eq("and from the detail", detail.resolution, 8)

  T.contains("an EDID is copied", b.ask("TOV SET ENC 001 EDID COPY 002"), "[SUCCESS]")
  status = Protocol.parseStatus(b.lines("TOV GET STATUS"))
  T.eq("and the status names the decoder it came from", status.encoders[1].edid, "CP002")
  T.eq("for that encoder alone", status.encoders[2].edid, "DF000")
  detail = Protocol.parseEndpointStatus(Protocol.Kind.ENCODER, b.lines("TOV GET ENC 001 STATUS"))[1]
  T.eq("and so does the detail", detail.edid, "CP002")

  T.contains("the analog audio input is selected", b.ask("TOV SET ENC 001 AUDIO INPUT ANA"), "[SUCCESS]")
  detail = Protocol.parseEndpointStatus(Protocol.Kind.ENCODER, b.lines("TOV GET ENC 001 STATUS"))[1]
  T.eq("and read back", detail.audioInput, "ANA")

  T.eq(
    "id 000 sets the mode of every decoder",
    b.ask("TOV SET DEC 000 MODE VW"),
    line("TOV SET DEC 000 MODE VW", "[SUCCESS]Set all decoders to video wall mode.")
  )
  T.eq("each of them", { b.emu.decoders[1].mode, b.emu.decoders[2].mode }, { "VW", "VW" })
  status = Protocol.parseStatus(b.lines("TOV GET STATUS"))
  T.eq("as the status shows", { status.decoders[1].mode, status.decoders[2].mode }, { "VW", "VW" })

  b.ask("TOV SET GPIO 02 DIR OUT")
  b.ask("TOV SET GPIO 02 LEVEL High")
  T.contains("a GPIO port's direction and level too", b.ask("TOV GET GPIO 2 STATUS"), "\r\n02     Out    1     1\r\n")

  b.ask("TOV SET DEC 000 MODE MX")
  b.ask("TOV SET DEC 001 SWITCH 002 ALL")
  status = Protocol.parseStatus(b.lines("TOV GET STATUS"))
  T.eq("a whole-decoder route shows in the From column", status.decoders[1].source, 2)
  b.ask("TOV SET DEC 001 SWITCH 001 VIDEO")
  status = Protocol.parseStatus(b.lines("TOV GET STATUS"))
  detail = Protocol.parseEndpointStatus(Protocol.Kind.DECODER, b.lines("TOV GET DEC 001 STATUS"))[1]
  T.eq("a signal pinned on its own does not", status.decoders[1].source, 2)
  T.eq("while the detail block shows its pin", { detail.fixed.video, detail.selected.video }, { 1, 1 })
  T.eq("and the others on the whole route", { detail.fixed.audio, detail.selected.audio }, { 0, 2 })
  b.ask("TOV SET DEC 001 SWITCH 000 VIDEO")
  detail = Protocol.parseEndpointStatus(Protocol.Kind.DECODER, b.lines("TOV GET DEC 001 STATUS"))[1]
  T.eq("unpinned, it follows the whole route again", { detail.fixed.video, detail.selected.video }, { 0, 2 })
  b.ask("TOV SET DEC 001 SWITCH 000 ALL")
  status = Protocol.parseStatus(b.lines("TOV GET STATUS"))
  detail = Protocol.parseEndpointStatus(Protocol.Kind.DECODER, b.lines("TOV GET DEC 001 STATUS"))[1]
  T.eq("which is cleared with ALL 000", { status.decoders[1].source, detail.selected.video }, { 0, 0 })
  b.close()
end

T.section("Replies a controller on firmware 1.10.01 gave")
do
  local b = bench({
    encoders = { [1] = {}, [2] = {} },
    decoders = { [1] = { wall = 1 }, [2] = { hdmi = false } },
  })
  local parameter = '[ERROR]Unknown parameter. Type "HELP" for more reference.'
  local outOfRange = '[ERROR]DEC param out of range. Type "HELP" for more reference.'
  for _, case in ipairs({
    { "TOV SET DEC 001 MODE VW", "[SUCCESS]Set decoder 001 to video wall mode." },
    { "TOV SET DEC 002 MODE VW", "[ERROR]Decoder 002 not assign to video wall." },
    { "TOV SET DEC 002 MODE MX", "[SUCCESS]Set decoder 002 to matrix mode." },
    { "TOV APPLY WALL 01 PRESET 01", "[SUCCESS]Apply preset: Preset 1." },
    { "TOV APPLY WALL 02 PRESET 01", "[ERROR]Video wall 2 does not exist." },
    { "TOV APPLY WALL 10 PRESET 01", "[ERROR]Video wall index range: 1~9." },
    { "TOV SET ENC 001 EDID COPY 001", "[SUCCESS]Copy decoder 001 edid to encoder 001." },
    { "TOV SET ENC 002 EDID COPY 002", "[ERROR]Decoder 002 not connect." },
    {
      "TOV SET ENC 001 EDID DEFAULT 00",
      "[SUCCESS]Set encoder 001 edid with default edid: 1080P,Stereo Audio 2.0 SDR.",
    },
    { "TOV SET DEC 001 OUTPUT RESOLUTION 00", "[SUCCESS]Set decoder 001 resolution to Bypass." },
    { "TOV SET DEC 001 OUTPUT RESOLUTION 01", "[SUCCESS]Set decoder 001 resolution to 1080p@50Hz." },
    { "TOV SET DEC 001 OUTPUT RESOLUTION 1", "[SUCCESS]Set decoder 001 resolution to 1080p@50Hz." },
    { "TOV SET DEC 001 OUTPUT RESOLUTION 08", "[SUCCESS]Set decoder 001 resolution to 2160p@60Hz." },
    { "TOV SET DEC 001 OUTPUT RESOLUTION 13", "[SUCCESS]Set decoder 001 resolution to 1920x1200@60Hz." },
    { "TOV SET DEC 001 OUTPUT RESOLUTION 14", outOfRange },
    { "TOV SET DEC 001 OUTPUT RESOLUTION 99", outOfRange },
    { "TOV SET ENC 002 AUDIO INPUT ANA", "[SUCCESS]Set encoder 002 audio select analog." },
    { "TOV SET ENC 001 AUDIO INPUT HDMI", "[SUCCESS]Set encoder 001 audio select hdmi." },
    { "TOV SET ENC 002 LED ON 90", "[SUCCESS]Flash power LED on encoder 002 and keep 90 seconds." },
    { "TOV SET DEC 002 LED ON 90", "[SUCCESS]Flash power LED on decoder 002 and keep 90 seconds." },
    { "TOV SET ENC 000 LED ON 90", "[SUCCESS]Flash power LED on all encoders and keep 90 seconds." },
    { "TOV SET DEC 000 LED ON 90", "[SUCCESS]Flash power LED on all decoders and keep 90 seconds." },
    { "TOV SET DEC 001 LED ON 1", "[SUCCESS]Flash power LED on decoder 001 and keep 1 seconds." },
    { "TOV SET DEC 002 IR SEND", "[SUCCESS]Send IR data to decoder 002 done." },
    { "TOV SET ENC 002 IR SEND", "[SUCCESS]Send IR data to encoder 002 done." },
    { "TOV SET DEC 000 IR SEND", "[SUCCESS]Send IR data to all decoders done." },
    { "TOV SET ENC 000 IR SEND 0000 006D", "[SUCCESS]Send IR data to all encoders done." },
    { "TOV SET DEC 002 RELAY 3 OPEN", "[ERROR]IO number error." },
    { "TOV SET DEC 002 IO 3 OUT 1", "[ERROR]IO number error." },
    { "TOV SET ENC 001 RELAY 0 CLOSE", "[ERROR]IO number error." },
    { "TOV SET DEC 002 IO 1 OUT 2", "[ERROR]DEC" .. UNKNOWN },
    { "TOV SET DEC 002 GUEST ON BR 12 BIT 8n1", "[ERROR]Baudrate value error." },
    { "TOV SET DEC 002 GUEST ON BR 12 BIT 9x9", "[ERROR]Baudrate value error." },
    { "TOV SET DEC 002 GUEST ON BR 5 BIT 9x9", "[ERROR]Data bits: 5~8." },
    { "TOV SET ENC 002 GUEST OFF BR 9 BIT 4n1", "[ERROR]Data bits: 5~8." },
    { "TOV SET DEC 002 GUEST ON BR 05 BIT 7e1", "[SUCCESS]Set serial guest mode config done." },
    { "TOV SET GPIO 01 DIR OUT", "[SUCCESS]Set GPIO 01 as output port." },
    { "TOV SET GPIO 01 DIR IN", "[SUCCESS]Set GPIO 01 as input port." },
    { "TOV SET GPIO 00 DIR IN", "[SUCCESS]Set all GPIO as input port." },
    { "TOV SET GPIO 01 LEVEL MED", '[ERROR]SET GPIO unknow param. Type "HELP" for more reference.' },
    { "TOV SET GPIO 01 DIR UP", '[ERROR]SET GPIO unknow param. Type "HELP" for more reference.' },
    { "TOV SET GPIO 05 DIR IN", "[ERROR]Param range error." },
    { "TOV GET GPIO 0 LEVEL", "[SUCCESS]Get all GPIO real input level: 1 1 1 1." },
    { "TOV GET GPIO 00 LEVEL", "[SUCCESS]Get all GPIO real input level: 1 1 1 1." },
    { "TOV GET GPIO 1 LEVEL EXTRA", "[SUCCESS]Get GPIO 01 real input level 1." },
    { "TOV GET GPIO 5 LEVEL", "[ERROR]Param range error." },
    { "TOV GET", parameter },
    { "TOV SET", parameter },
    { "TOV SET FOO", parameter },
    { "TOV  GET  GPIO  1  LEVEL", "[ERROR]Command not found." },
    { "   TOV GET GPIO 1 LEVEL   ", "[SUCCESS]Get GPIO 01 real input level 1." },
  }) do
    T.eq(case[1], b.ask(case[1]), line(case[1], case[2]))
  end
  T.eq("the stored audio input is the word it was set with", b.emu.encoders[2].audioInput, "ANA")
  T.eq("an IR code with no data is sent as one", b.emu.irSends[1], { kind = "DEC", id = 2, words = "" })
  T.eq("a refused guest setting changes nothing", b.emu.decoders[2].guest.bits, "7e1")
  T.eq("a refused video-wall mode leaves the decoder as it was", b.emu.decoders[2].mode, "MX")
  for _, command in ipairs({ "TOV GET WALL 00 STATUS", "TOV GET WALL 0 STATUS" }) do
    T.eq(command, b.ask(command), block(command, b.emu:wallBlock()))
  end
  b.close()
end

T.section("A video wall")
do
  local b = bench({ decoders = { [1] = { wall = 1 }, [2] = { wall = 1 }, [3] = {} } })
  b.ask("TOV SET DEC 001 SWITCH 002 VIDEO")
  T.eq(
    "its status block",
    b.ask("TOV GET WALL 01 STATUS"),
    block(
      "TOV GET WALL 01 STATUS",
      table.concat({
        string.rep("=", 64),
        "              X4UH-CB Video Wall Info",
        "              FW Version: 1.10.03",
        "",
        "VW  Col    Row    CfgSel  Name",
        "01  02     01     01      NULL",
        "    OutID",
        "    001 002",
        "    Cfg    Name",
        "    01     Preset 1",
        "           Class  From    Screen",
        "           A      001     H01V01 H02V01",
        string.rep("=", 64),
        "",
      }, "\r\n")
    )
  )
  T.contains("there is no other", b.ask("TOV GET WALL 02 STATUS"), "No Video Wall")
  T.contains("its decoders start in matrix mode", b.ask("TOV GET STATUS"), "  00   MX\r\n")
  for _, case in ipairs({
    { "TOV APPLY WALL 01 PRESET 03", "[ERROR]Video wall 1 config 3 does not exist." },
    { "TOV APPLY WALL 01 PRESET 01", "[SUCCESS]Apply preset: Preset 1." },
    { "TOV SET DEC 001 SWITCH 002 VIDEO", "[ERROR]Decoder 001 can not change source in vw mode." },
    { "TOV SET DEC 001 SWITCH 000 ALL", "[ERROR]Decoder 001 can not change source in vw mode." },
    {
      "TOV SET DEC 000 SWITCH 002 ALL",
      "[ERROR]Decoder 001 can not change source in vw mode.\r\n"
        .. "[ERROR]Decoder 002 can not change source in vw mode.\r\n"
        .. "[SUCCESS]Set all decoders from encoder 002.",
    },
    { "TOV SET DEC 001 OUTPUT OFF", "[SUCCESS]Set decoder 001 output off." },
  }) do
    T.eq(case[1], b.ask(case[1]), line(case[1], case[2]))
  end
  local status = b.ask("TOV GET STATUS")
  T.contains("the Mode column reads VW and the wall's number", status, "  00   VW01\r\n")
  T.contains("but the detail block only VW", b.ask("TOV GET DEC 001 STATUS"), "  VW     00    0")
  local rows = Protocol.parseStatus(b.lines("TOV GET STATUS")).decoders
  T.eq("both are video-wall mode", { rows[1].mode, rows[2].mode, rows[3].mode }, { "VW", "VW", "MX" })
  T.eq("on the wall's source", { rows[1].source, rows[2].source, rows[3].source }, { 1, 1, 2 })
  b.ask("TOV SET DEC 001 MODE MX")
  T.eq(
    "one put back in matrix mode takes a route",
    b.ask("TOV SET DEC 001 SWITCH 002 VIDEO"),
    line("TOV SET DEC 001 SWITCH 002 VIDEO", "[SUCCESS]Set decoder 001 video from encoder 002.")
  )
  b.ask("TOV SET DEC 001 MODE VW")
  T.eq("and loses it in the wall", { b.emu.decoders[1].fixed.video, b.emu.decoders[1].routes.video }, { 0, 1 })
  b.close()
end

T.section("Words after a complete command are ignored")
do
  local b = bench({ decoders = { [1] = { wall = 1 }, [2] = {} } })
  for _, case in ipairs({
    { "TOV SET DEC 001 SWITCH 002 VIDEO XX", "[SUCCESS]Set decoder 001 video from encoder 002." },
    { "TOV SET DEC 001 OUTPUT OFF XX", "[SUCCESS]Set decoder 001 output off." },
    { "TOV SET DEC 001 OUTPUT MUTE ON ALL", "[SUCCESS]Set decoder 001 output mute on." },
    { "TOV SET DEC 001 OUTPUT OSD OFF XX", "[SUCCESS]Hide OSD on decoder 001." },
    { "TOV SET DEC 001 OUTPUT RESOLUTION 01 XX", "[SUCCESS]Set decoder 001 resolution to 1080p@50Hz." },
    { "TOV SET DEC 001 MODE VW XX", "[SUCCESS]Set decoder 001 to video wall mode." },
    { "TOV SET DEC 001 LED ON 1 XX", "[SUCCESS]Flash power LED on decoder 001 and keep 1 seconds." },
    { "TOV SET ENC 002 AUDIO INPUT ANA XX", "[SUCCESS]Set encoder 002 audio select analog." },
    -- But a word in the place of one it wants is not.
    { "TOV SET DEC 002 OUTPUT MUTE", "[ERROR]DEC" .. UNKNOWN },
    { "TOV SET DEC 002 OUTPUT AUDIO MUTE ON", "[ERROR]DEC" .. UNKNOWN },
    { "TOV SET DEC 002 AUDIO MUTE ON", "[ERROR]DEC" .. UNKNOWN },
    { "TOV SET DEC 002 OUTPUT ONE", "[ERROR]DEC" .. UNKNOWN },
  }) do
    T.eq(case[1], b.ask(case[1]), line(case[1], case[2]))
  end
  Local.advance(1000)
  local one, two = b.emu.decoders[1], b.emu.decoders[2]
  T.eq("and each does what it says", {
    one.routes.video,
    one.output,
    one.mute,
    one.resolution,
    one.mode,
    b.emu.encoders[2].audioInput,
  }, { 1, false, true, 1, "VW", "ANA" })
  T.eq("where a refused one does nothing", { two.output, two.mute }, { true, false })
  b.close()
end

T.section("A source drops its signal to read a copied EDID")
do
  local b = bench({ encoders = { [1] = {}, [2] = {}, [3] = { signal = false } } })
  local function signals()
    local status = Protocol.parseStatus(b.lines("TOV GET STATUS"))
    return { status.encoders[1].signal, status.encoders[2].signal, status.encoders[3].signal }
  end
  local SIGNAL = Fixtures.EDID_SIGNAL_MS
  b.ask("TOV SET ENC 001 EDID COPY 001")
  b.ask("TOV SET ENC 003 EDID COPY 001")
  T.eq("not at once", signals(), { true, true, false })
  Local.advance(SIGNAL.off)
  T.eq("but some seconds later, for that encoder alone", signals(), { false, true, false })
  T.eq(
    "in its detail block too",
    Protocol.parseEndpointStatus("ENC", b.lines("TOV GET ENC 001 STATUS"))[1].signal,
    false
  )
  Local.advance(SIGNAL.on - SIGNAL.off)
  T.eq("until it has read it, and only where there is a source", signals(), { true, true, false })
  b.ask("TOV SET ENC 001 EDID DEFAULT 00")
  T.eq("the default EDID shows at once", b.emu.encoders[1].edid, "DF000")
  b.close()

  b = bench({ edidSignalMs = { off = 100, on = 300 } })
  b.ask("TOV SET ENC 001 EDID COPY 001")
  Local.advance(100)
  T.contains("as soon as a test says", b.ask("TOV GET STATUS"), "  On /Off\r\n")
  Local.advance(200)
  T.excludes("and for as long", b.ask("TOV GET STATUS"), "  On /Off\r\n")
  b.close()

  b = bench({ edidSignalMs = false })
  b.ask("TOV SET ENC 001 EDID COPY 001")
  Local.advance(SIGNAL.off)
  T.excludes("or not at all", b.ask("TOV GET STATUS"), "  On /Off\r\n")
  b.close()
end

T.section("A GPIO port driven to a level becomes an output")
do
  local b = bench()
  local function row(port)
    return b.ask(string.format("TOV GET GPIO %d STATUS", port)):match(string.format("\r\n(%02d     [^\r]*)\r\n", port))
  end
  T.eq("an input's Set column is a dash", row(1), "01     In     -     1")
  b.ask("TOV SET GPIO 01 LEVEL Low")
  T.eq("a level makes it an output", row(1), "01     Out    0     1")
  b.ask("TOV SET GPIO 01 DIR IN")
  T.eq("an input again hides the level it keeps", row(1), "01     In     -     1")
  b.ask("TOV SET GPIO 01 DIR OUT")
  T.eq("and an output again shows it", row(1), "01     Out    0     1")
  b.ask("TOV SET GPIO 0 DIR IN")
  b.emu.gpio[3].input = 0
  local all = b.ask("TOV GET GPIO 00 STATUS")
  T.eq(
    "port 0 is all four, in one block",
    all,
    block(
      "TOV GET GPIO 00 STATUS",
      table.concat({
        RULE,
        "              X4UH-CB GPIO Info",
        "              FW Version: 1.10.03",
        "",
        "GPIO   DIR    Set   Get",
        "01     In     -     1",
        "02     In     -     1",
        "03     In     -     0",
        "04     In     -     1",
        RULE,
        "",
      }, "\r\n")
    )
  )
  T.eq(
    "and their levels on one line",
    b.ask("TOV GET GPIO 0 LEVEL"),
    line("TOV GET GPIO 0 LEVEL", "[SUCCESS]Get all GPIO real input level: 1 1 0 1.")
  )
  b.ask("TOV SET GPIO 00 DIR OUT")
  T.eq("which turns all four", { row(1), row(4) }, { "01     Out    0     1", "04     Out    1     1" })
  b.close()
end

T.section("Tabs, and the longest line")
do
  local b = bench()
  local level = "[SUCCESS]Get GPIO 01 real input level 1."
  T.eq("a tab separates words but is not echoed", b.send("TOV\tGET\tGPIO\t1\tLEVEL\r"), line("TOVGETGPIO1LEVEL", level))
  local long = "TOV GET GPIO 1 LEVEL " .. string.rep("A", 2100)
  T.eq("past 1999 bytes nothing is echoed", b.ask(long), line(long:sub(1, 1999), level))
  T.eq("or run", b.emu.log[#b.emu.log], long:sub(1, 1999))
  local cut = string.rep(" ", 1990) .. "TOV GET GPIO 1 LEVEL"
  T.eq(
    "so a command that crosses the 1999th byte is cut short",
    b.ask(cut),
    line(cut:sub(1, 1999), '[ERROR]Unknown parameter. Type "HELP" for more reference.')
  )
  b.send(string.rep(" ", 1000))
  T.eq(
    "however many writes the line came in",
    b.send(string.rep(" ", 990) .. "TOV GET GPIO 1 LEVEL\r"),
    line(string.rep(" ", 990) .. "TOV GET G", '[ERROR]Unknown parameter. Type "HELP" for more reference.')
  )
  b.close()
end

T.section("An IR code on a line over 1984 characters is refused")
do
  local b = bench()
  --- An IR SEND line exactly `length` characters long.
  local function irLine(length)
    local text = "TOV SET DEC 001 IR SEND 0000 006D 0000 0010"
    while #text + 5 <= length do
      text = text .. " 0016"
    end
    return text .. string.rep("1", length - #text)
  end
  local longest, over = irLine(1984), irLine(1985)
  T.eq("1984 characters are sent, over 3 s", b.ask(longest), longest .. "\r\n")
  Local.advance(3000)
  T.eq("and taken", b.client.received, line(longest, "[SUCCESS]Send IR data to decoder 001 done."))
  T.eq("1985 are not answered at once", b.ask(over), over .. "\r\n")
  Local.advance(460)
  T.eq("nor for close to half a second", b.client.received, over .. "\r\n")
  Local.advance(40)
  T.eq("and then refused", b.client.received, line(over, "[ERROR]IR data format is illegal."))
  T.eq("and not sent", #b.emu.irSends, 1)
  b.close()
end

T.section("Commands for every endpoint, word for word")
do
  local b = bench()
  for _, case in ipairs({
    { "TOV SET DEC 000 OUTPUT ON", "[SUCCESS]Set all decoders output on." },
    { "TOV SET DEC 000 OUTPUT OSD OFF", "[SUCCESS]Hide OSD on all decoders." },
    { "TOV SET DEC 000 OUTPUT RESOLUTION 00", "[SUCCESS]Set all decoders resolution to Bypass." },
    { "TOV SET DEC 000 MODE VW", "[ERROR]No decoder assigned to video wall." },
    { "TOV SET DEC 000 SWITCH 000 RS232", "[SUCCESS]Set all decoders unlocking RS232 signals." },
    { "TOV SET DEC 000 SWITCH 000 ALL", "[SUCCESS]Set all decoders VARSUC unselect encoder." },
    { "TOV SET DEC 000 GUEST", "[ERROR]Command does not support setting all decoders." },
    { "TOV SET ENC 000 AUDIO INPUT HDMI", "[SUCCESS]Set all encoders audio select hdmi." },
  }) do
    T.eq(case[1], b.ask(case[1]), line(case[1], case[2]))
  end
  b.close()
end

T.section("An offline decoder takes no route, and a rebooted endpoint goes offline and returns")
do
  local b = bench({
    rebootMs = Fixtures.REBOOT_MS,
    encoders = { [1] = { signal = false }, [2] = { signal = false } },
    decoders = { [1] = { hdmi = false }, [2] = {} },
  })
  T.eq(
    "REBOOT is answered at once",
    b.ask("TOV SET DEC 002 REBOOT"),
    line("TOV SET DEC 002 REBOOT", "[SUCCESS]Set decoder 002 reboot and apply all the new config.")
  )
  Local.advance(11000)
  T.truthy("the decoder is still online 11 s on", b.emu.decoders[2].online)
  Local.advance(1000)
  T.falsy("and offline at 12 s", b.emu.decoders[2].online)
  local status = b.ask("TOV GET STATUS")
  T.contains("with the display it had", status, "  Off/On    00   MX\r\n")
  T.contains("where an encoder online with no signal reads On /Off", status, "  On /Off\r\n")
  T.eq(
    "a route to it is refused",
    b.ask("TOV SET DEC 002 SWITCH 001 ALL"),
    line("TOV SET DEC 002 SWITCH 001 ALL", "[ERROR]Decoder 002 is offline.")
  )
  T.eq("and not made", b.emu.decoders[2].route, 0)
  T.eq(
    "one to every decoder is refused for it and made for the others",
    b.ask("TOV SET DEC 000 SWITCH 001 VIDEO"),
    line(
      "TOV SET DEC 000 SWITCH 001 VIDEO",
      "[ERROR]Decoder 002 is offline.\r\n[SUCCESS]Set all decoders video from encoder 001."
    )
  )
  T.eq("and kept for it too", { b.emu.decoders[1].fixed.video, b.emu.decoders[2].fixed.video }, { 1, 1 })
  b.ask("TOV SET DEC 000 SWITCH 000 VIDEO")
  for _, args in ipairs({
    "OUTPUT MUTE OFF",
    "OUTPUT RESOLUTION 00",
    "CEC SEND 40 04",
    "IR SEND 0000 006D",
    "LED ON 1",
    "RELAY 1 OPEN",
    "GUEST ON BR 5 BIT 8n1",
    "SENDGUEST HEX 41",
    "GUEST",
    "REBOOT",
  }) do
    local command = "TOV SET DEC 002 " .. args
    T.eq("it refuses " .. args, b.ask(command), line(command, "[ERROR]Decoder 002 is offline."))
  end
  T.eq(
    "its EDID cannot be copied",
    b.ask("TOV SET ENC 001 EDID COPY 002"),
    line("TOV SET ENC 001 EDID COPY 002", "[ERROR]Decoder 002 is offline.")
  )
  T.eq(
    "while its output is still set",
    b.ask("TOV SET DEC 002 OUTPUT ON"),
    line("TOV SET DEC 002 OUTPUT ON", "[SUCCESS]Set decoder 002 output on.")
  )
  Local.advance(31000)
  T.falsy("it is still offline at 43 s", b.emu.decoders[2].online)
  Local.advance(1000)
  T.truthy("and back at 44 s", b.emu.decoders[2].online)
  T.eq(
    "when it takes a route again",
    b.ask("TOV SET DEC 002 SWITCH 001 ALL"),
    line("TOV SET DEC 002 SWITCH 001 ALL", "[SUCCESS]Set decoder 002 from encoder 001.")
  )

  b.ask("TOV SET ENC 000 REBOOT")
  Local.advance(12000)
  T.eq(
    "id 000 reboots every endpoint of the kind",
    { b.emu.encoders[1].online, b.emu.encoders[2].online },
    { false, false }
  )
  T.truthy("and no other", b.emu.decoders[1].online)
  T.contains("an encoder that had no signal reads Off/Off", b.ask("TOV GET STATUS"), "  Off/Off\r\n")
  Local.advance(32000)
  T.eq("until they are back", { b.emu.encoders[1].online, b.emu.encoders[2].online }, { true, true })
  b.close()

  b = bench()
  b.ask("TOV SET DEC 001 REBOOT")
  Local.advance(60000)
  T.truthy("without the option a rebooted endpoint stays online", b.emu.decoders[1].online)
  b.close()
end

T.section("A controller whose network came back lists its endpoints offline for a while")
do
  local b = bench({ networkReturnMs = 9000, decoders = { [1] = {}, [2] = { online = false } } })
  local function online()
    local status = Protocol.parseStatus(b.lines("TOV GET STATUS"))
    return { status.encoders[1].online, status.decoders[1].online, status.decoders[2].online }
  end
  T.eq("online before", online(), { true, true, false })
  b.emu:networkReturned()
  T.eq("every one is offline once it is back", online(), { false, false, false })
  T.contains("with the signal it had", b.ask("TOV GET STATUS"), "  Off/On \r\n")
  T.contains("and the display", b.ask("TOV GET STATUS"), "  Off/On    00   MX\r\n")
  T.eq(
    "in its detail block too",
    Protocol.parseEndpointStatus("DEC", b.lines("TOV GET DEC 001 STATUS"))[1].online,
    false
  )
  T.eq(
    "and refuses new serial settings",
    b.ask("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1"),
    line("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1", "[ERROR]Decoder 001 is offline.")
  )
  T.falsy("which it does not keep", b.emu.decoders[1].guest.enabled)
  Local.advance(8000)
  T.eq("still 8 s on", online(), { false, false, false })
  Local.advance(1000)
  T.eq("and online again after 9 s, except one that is gone", online(), { true, true, false })
  T.eq(
    "when it takes the settings",
    b.ask("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1"),
    line("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1", "[SUCCESS]Set serial guest mode config done.")
  )
  b.close()

  b = bench()
  b.emu:networkReturned()
  Local.advance(Fixtures.NETWORK_RETURN_MS - 1000)
  T.contains("by default as long as on firmware 1.10.01", b.ask("TOV GET STATUS"), "  Off/On \r\n")
  Local.advance(1000)
  T.contains("and no longer", b.ask("TOV GET STATUS"), "  On /On \r\n")
  b.close()
end

T.section("Firmware 1.10.01")
do
  local b = bench({ firmware = "1.10.01(L)" })
  T.eq(
    "greets with its version",
    b.client.received,
    OPTIONS .. GREETING:gsub("FW Version: 1%.10%.03", "FW Version: 1.10.01")
  )
  T.contains("TOV GET STATUS gives it whole", b.ask("TOV GET STATUS"), "\r\n              FW Version: 1.10.01(L)\r\n")
  for _, command in ipairs({ "TOV GET DEC 001 STATUS", "TOV GET GPIO 1 STATUS", "TOV GET WALL 01 STATUS" }) do
    T.contains(command, b.ask(command), "\r\n              FW Version: 1.10.01\r\n")
  end
  T.eq(
    "does not know SENDGUEST",
    b.ask("TOV SET DEC 001 SENDGUEST HEX 41"),
    line("TOV SET DEC 001 SENDGUEST HEX 41", "[ERROR]DEC" .. UNKNOWN)
  )
  b.close()

  b = bench({ firmware = "1.10.01(L)", sendGuest = "accept" })
  T.contains("or does, as the options say", b.ask("TOV SET DEC 001 SENDGUEST HEX 41"), "[ERROR]Enable decoder 001")
  b.close()
end

T.section("HELP")
do
  local b = bench()
  local list = hardware("help.txt")
  T.eq("is the command list a controller prints", { list:sub(1, #RULE + 2), list:sub(-(#RULE + 2)), #list }, {
    RULE .. "\r\n",
    RULE .. "\r\n",
    16803,
  })
  for _, command in ipairs({ "HELP", "?", "HELP BAD", "? TOV GET STATUS", "help" }) do
    T.eq(command, b.ask(command), block(command, list))
  end
  b.close()

  -- Without the list to print, the short text of before.
  b = bench({ help = false })
  local short = table.concat({
    "/*Help And Status Commands*/",
    "?/HELP: Print help information.",
    "TOV GET STATUS: Get all status.",
  }, "\r\n")
  for _, command in ipairs({ "HELP", "?" }) do
    T.eq(command .. " without the list", b.ask(command), line(command, short))
  end
  b.close()
end

T.section("RESET asks first")
do
  local b = bench({ decoders = { [1] = { source = 2 } } })
  local function question(scope)
    return string.format('Sure to RESET %s to default settings? Type "Yes" after next prompt to confirm...', scope)
  end
  local parameter = '[ERROR]Unknown parameter. Type "HELP" for more reference.'
  for _, case in ipairs({
    { "TOV SET RESET", "system" },
    { "TOV SET RESET NETWORK", "network config" },
    { "TOV SET RESET ALL", "system and network" },
  }) do
    T.eq(case[1], b.ask(case[1]), line(case[1], question(case[2])))
    T.eq(case[1] .. ": No cancels", b.ask("No"), line("No", "[SUCCESS]RESET process ignored."))
  end
  b.ask("TOV SET RESET")
  T.eq("any other answer cancels too", b.ask("Maybe"), line("Maybe", "[ERROR]Error answer, RESET process ignored."))
  T.eq("and the question is no longer open", b.ask("No"), line("No", "[ERROR]Command not found."))
  b.ask("TOV SET RESET BAD")
  T.eq("trailing text asks nothing", b.ask("TOV GET INVALID"), line("TOV GET INVALID", parameter))

  -- The reference gives Yes no reply: it starts the reset and can end the session.
  b.ask("TOV SET RESET ALL")
  T.eq("Yes is echoed and not answered", b.ask("Yes"), "Yes\r\n")
  T.falsy("the connection that confirmed is closed", b.client.open)
  T.eq("and the emulator keeps its state", b.emu.decoders[1].routes.video, 2)
  T.eq("with the question closed", b.ask("TOV GET INVALID", b.connect()), line("TOV GET INVALID", parameter))
  b.close()
end

T.section("The guest-port configuration")
do
  local b = bench()
  local function guest(kind, id)
    local detail = Protocol.parseEndpointStatus(kind, b.lines(Protocol.getEndpointStatus(kind, id)))[id]
    return { detail.guestEnabled, detail.guestBaud, detail.guestBits }
  end
  T.eq("is off at 115200 8n1 to begin with", guest("DEC", 1), { false, 115200, "8n1" })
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
  local b = bench()
  local refused = "[ERROR]Decoder 001 can not change source in guest mode."
  b.ask("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1")
  T.eq("refused", b.ask("TOV SET DEC 001 SWITCH 002 RS232"), line("TOV SET DEC 001 SWITCH 002 RS232", refused))
  T.eq("and the route is left alone", b.emu.decoders[1].routes.serial, 0)
  T.eq(
    "another decoder takes it",
    b.ask("TOV SET DEC 002 SWITCH 002 RS232"),
    line("TOV SET DEC 002 SWITCH 002 RS232", "[SUCCESS]Set decoder 002 RS232 from encoder 002.")
  )
  T.eq(
    "id 000 is refused for the one that would not, and taken by the other",
    b.ask("TOV SET DEC 000 SWITCH 001 RS232"),
    line("TOV SET DEC 000 SWITCH 001 RS232", refused .. "\r\n[SUCCESS]Set all decoders RS232 from encoder 001.")
  )
  T.eq("whose route changes", { b.emu.decoders[1].routes.serial, b.emu.decoders[2].routes.serial }, { 0, 1 })
  T.eq(
    "the other signals still switch",
    b.ask("TOV SET DEC 001 SWITCH 002 VIDEO"),
    line("TOV SET DEC 001 SWITCH 002 VIDEO", "[SUCCESS]Set decoder 001 video from encoder 002.")
  )
  T.eq(
    "and so does ALL",
    b.ask("TOV SET DEC 001 SWITCH 002 ALL"),
    line("TOV SET DEC 001 SWITCH 002 ALL", "[SUCCESS]Set decoder 001 from encoder 002.")
  )
  T.eq("its RS-232 too", b.emu.decoders[1].routes.serial, 2)
  T.eq(
    "encoder 000 is taken all the same",
    b.ask("TOV SET DEC 001 SWITCH 000 RS232"),
    line("TOV SET DEC 001 SWITCH 000 RS232", "[SUCCESS]Set decoder 001 unlocking RS232 signals.")
  )
  T.eq("which leaves RS-232 on the whole route", b.emu.decoders[1].routes.serial, 2)
  b.ask("TOV SET DEC 001 SWITCH 000 ALL")
  T.eq("until that is cleared", b.emu.decoders[1].routes.serial, 0)
  b.ask("TOV SET DEC 001 GUEST OFF BR 5 BIT 8n1")
  T.eq(
    "GUEST OFF gives the route back",
    b.ask("TOV SET DEC 001 SWITCH 001 RS232"),
    line("TOV SET DEC 001 SWITCH 001 RS232", "[SUCCESS]Set decoder 001 RS232 from encoder 001.")
  )
  T.eq("for real", b.emu.decoders[1].routes.serial, 1)
  b.close()
end

T.section("SENDGUEST")
do
  local b = bench()
  for _, case in ipairs({ { "DEC", "decoder" }, { "ENC", "encoder" } }) do
    local command = "TOV SET " .. case[1] .. " 002 SENDGUEST HEX 41"
    T.eq(
      "refused for a port that is not set GUEST ON: " .. case[2],
      b.ask(command),
      line(
        command,
        ('[ERROR]Enable %s 002 serial guest mode first by "SET %s [%s] ON GUEST BR [br] BIT [bit]".'):format(
          case[2],
          case[1],
          case[1]:lower()
        )
      )
    )
  end
  T.eq("and nothing sent", #b.emu.serialSends, 0)
  b.ask("TOV SET DEC 000 GUEST ON BR 5 BIT 8n1")
  b.ask("TOV SET ENC 000 GUEST ON BR 5 BIT 8n1")

  local other = b.connect()
  other.received = ""
  local verdict =
    line("TOV SET DEC 001 SENDGUEST HEX 48 65 0d", "[SUCCESS]Set decoder 001 serial guest message success.")
  T.eq("prints its verdict", b.ask("TOV SET DEC 001 SENDGUEST HEX 48 65 0d"), verdict)
  Local.advance(5000)
  T.eq("and nothing a device sends back, however long one waits", b.client.received, verdict)
  T.eq("on any connection", other.received, verdict)
  b.ask("TOV SET ENC 002 SENDGUEST ASCII Hello there")
  T.eq("hex bytes reach the port", b.emu.serialSends[1], { kind = "DEC", id = 1, data = "He\r" })
  T.eq("and text as it was typed", b.emu.serialSends[2], { kind = "ENC", id = 2, data = "Hello there" })
  T.falsy("without guest mode", b.emu.console.guest)

  local DONE = "[SUCCESS]Set decoder 001 serial guest message success."
  local TOO_LONG = "[ERROR]The data length exceeds 200 bytes."
  --- What a SENDGUEST to decoder 1 is answered, and what leaves its port.
  local function send(message)
    b.emu.serialSends = {}
    local said = b.ask("TOV SET DEC 001 SENDGUEST " .. message):match("(%[%u+%][^\r]*)")
    local sent = b.emu.serialSends[1]
    return { said, sent and sent.data }
  end
  local function hex(count, between)
    return "HEX " .. string.rep("41", count, between)
  end
  T.eq("67 bytes with spaces between them fit", send(hex(67, " ")), { DONE, string.rep("A", 67) })
  T.eq("68 do not", send(hex(68, " ")), { TOO_LONG })
  T.eq("100 fit with none", send(hex(100, "")), { DONE, string.rep("A", 100) })
  T.eq("101 do not", send(hex(101, "")), { TOO_LONG })
  T.eq("200 characters of text fit", send("ASCII " .. string.rep("b", 200)), { DONE, string.rep("b", 200) })
  T.eq("201 do not", send("ASCII " .. string.rep("b", 201)), { TOO_LONG })
  T.eq("text keeps its spaces", send("ASCII a  b C"), { DONE, "a  b C" })
  T.eq("a lone digit is a byte", send("HEX 4"), { DONE, "\4" })
  T.eq("what is not hex is taken and sends nothing", send("HEX ZZ"), { DONE })
  T.eq("so is nothing at all", send("HEX"), { DONE })

  b.emu.serialSends = {}
  -- Firmware older than 1.10.03, as a real controller answered.
  b.emu.sendGuest = "reject"
  T.eq(
    "hex refused",
    b.ask("TOV SET DEC 001 SENDGUEST HEX 48 65"),
    line("TOV SET DEC 001 SENDGUEST HEX 48 65", "[ERROR]DEC" .. UNKNOWN)
  )
  T.eq(
    "text refused",
    b.ask("TOV SET ENC 001 SENDGUEST ASCII Hello"),
    line("TOV SET ENC 001 SENDGUEST ASCII Hello", "[ERROR]ENC" .. UNKNOWN)
  )
  T.eq("and nothing reaches a port", #b.emu.serialSends, 0)
  T.eq(
    "the port can still be configured",
    b.ask("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1"),
    line("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1", "[SUCCESS]Set serial guest mode config done.")
  )
  b.close()
end

T.section("EXITGUEST at a normal prompt closes the connection")
do
  local b = bench()
  local other = b.connect()
  other.received = ""
  T.eq("after an empty line and a prompt", b.ask("EXITGUEST"), "EXITGUEST\r\n\r\nX4UH-CB> ")
  T.falsy("the connection that sent it is closed", b.client.open)
  T.eq("with no verdict for anyone", other.received, "EXITGUEST\r\n\r\nX4UH-CB> ")
  T.truthy("and no other connection is", other.open)
  T.eq("the same with text after it", b.ask("EXITGUEST BAD", other), "EXITGUEST BAD\r\n\r\nX4UH-CB> ")
  T.falsy("closed too", other.open)

  local third = b.connect()
  T.eq("typed in two halves", { b.send("EXIT", third), b.send("GUEST", third) }, { "EXIT", "GUEST" })
  T.eq("it is a command once its CR comes", b.send("\r", third), "\r\n\r\nX4UH-CB> ")
  T.falsy("and closes that connection", third.open)
  T.eq("in small letters too", b.ask("exitguest", b.connect()), "exitguest\r\n\r\nX4UH-CB> ")
  local last = b.connect()
  T.eq(
    "a new connection finds the command line as it was",
    b.ask("TOV GET GPIO 1 LEVEL", last),
    line("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1.")
  )
  b.close()

  -- What the reference gives: a verdict, and nothing about the connection.
  b = bench({ exitAtPrompt = "success" })
  T.eq("the reference's verdict", b.ask("EXITGUEST"), line("EXITGUEST", "[SUCCESS]Exit guest."))
  T.eq("and its error for text after it", b.ask("EXITGUEST BAD"), line("EXITGUEST BAD", "[ERROR]Command not found."))
  T.truthy("on a connection that stays open", b.client.open)
  b.emu.exitAtPrompt = "error"
  T.eq("the error any unknown word gets", b.ask("EXITGUEST"), line("EXITGUEST", "[ERROR]Command not found."))
  b.emu.exitAtPrompt = "silent"
  T.eq("or a prompt alone", b.ask("EXITGUEST"), "EXITGUEST\r\n" .. PROMPT)
  T.truthy("still open", b.client.open)
  b.close()
end

T.section("Guest mode on the one command line")
do
  local b = bench({ encoders = { [1] = {} }, decoders = { [1] = {}, [2] = {}, [3] = {} } })
  local emu = b.emu
  local function enter(client)
    return b.ask("TOV SET DEC 003 GUEST", client)
  end
  T.eq(
    "a decoder that is not there is refused",
    b.ask("TOV SET DEC 999 GUEST"),
    line("TOV SET DEC 999 GUEST", "[ERROR]Decoder 999 does not exist.")
  )
  T.eq(
    "and so is a port that is not set GUEST ON",
    enter(),
    line(
      "TOV SET DEC 003 GUEST",
      '[ERROR]Enable decoder 003 serial guest mode first by "SET DEC [dec] ON GUEST BR [br] BIT [bit]".'
    )
  )
  emu.decoders[2].guest = { enabled = true, baudIndex = 5, bits = "8n1" }
  emu.decoders[2].guestPortDown = true
  T.eq(
    "and a port set GUEST ON that the controller cannot connect to",
    b.ask("TOV SET DEC 002 GUEST"),
    "TOV SET DEC 002 GUEST\r\n[ERROR]Connect to decoder 002 guest port 6752 failed.\r\n\r\nX4UH-CB> "
  )
  T.falsy("none of them enters it", emu.console.guest)
  T.eq("and the command line goes on", b.ask(""), "\r\n" .. PROMPT)

  b.ask("TOV SET DEC 003 GUEST ON BR 5 BIT 8n1")
  T.eq(
    "and so is an entry within a second of GUEST ON, while the decoder restarts its guest listener",
    enter(),
    line("TOV SET DEC 003 GUEST", "[ERROR]Connect to decoder 003 guest port 6752 failed.")
  )
  Local.advance(1100)
  local other = b.connect()
  T.eq("entering it prints the echo and no prompt", enter(), "TOV SET DEC 003 GUEST\r\n")
  T.truthy("the command line is in guest mode", emu.console.guest)
  T.eq("nothing sent in it is echoed", b.send("ka 01 ff\r"), "")
  T.eq("it goes out of the port", emu.serialSends[#emu.serialSends], {
    kind = "DEC",
    id = 3,
    data = "ka 01 ff\r",
    guest = true,
  })
  local logged = #emu.log
  T.eq("another connection's Enter draws nothing", b.send("\r", other), "")
  T.eq("nor does its command", b.ask("TOV GET GPIO 1 LEVEL", other), "")
  local third = b.connect()
  T.eq("a new connection is greeted like any other", third.received, OPTIONS .. GREETING)
  T.eq("and then has no command line", b.send("\r", third), "")
  b.client:Close()
  T.truthy("closing the connection that asked does not end it", emu.console.guest)

  other.received = ""
  T.eq("EXITGUEST with no terminator is answered with no prompt", b.send("EXITGUEST", third), EXITED)
  T.falsy("guest mode is over", emu.console.guest)
  T.truthy("on a connection that stays open", third.open)
  T.eq("and every connection is told", other.received, EXITED)
  T.eq("the next CR is answered CR LF and the prompt", b.send("\r", third), "\r\n" .. PROMPT)
  T.eq("what was swallowed is not run afterwards", #emu.log, logged + 1)
  T.eq(
    "commands are run again",
    b.ask("TOV GET GPIO 1 LEVEL", third),
    "TOV GET GPIO 1 LEVEL\r\n[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\nX4UH-CB> "
  )
  T.eq(
    "and the connection that was swallowed has read all of it by its next CR",
    b.type("\r", other),
    "\r\n[SUCCESS]Exit guest.\r\n\r\nX4UH-CB> TOV GET GPIO 1 LEVEL\r\n"
      .. "[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\nX4UH-CB> \r\nX4UH-CB> "
  )

  enter(third)
  T.eq("the token is found anywhere in what is sent", b.send("abcEXITGUEST", third), EXITED)
  T.eq("what came before it went out of the port", emu.serialSends[#emu.serialSends].data, "abc")
  enter(third)
  T.eq("in any letter case", b.send("exitguest", third), EXITED)
  enter(third)
  T.eq("its first half draws nothing", b.send("EXIT", third), "")
  T.truthy("and leaves guest mode on", emu.console.guest)
  T.eq("its second half, in a later write, ends it", b.send("GUEST", third), EXITED)
  enter(third)
  b.send("EXIT", third)
  T.eq("but not from another connection", b.send("GUEST", other), "")
  T.truthy("guest mode goes on", emu.console.guest)
  T.eq("what follows the token is typed at the prompt", b.send("EXITGUEST\r", other), EXITED .. "\r\n" .. PROMPT)
  b.close()

  -- The reference shows a prompt after the verdict.
  b = bench({ promptAfterExit = true })
  b.ask("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1")
  Local.advance(1100)
  b.ask("TOV SET DEC 001 GUEST")
  T.eq("with a prompt after the verdict", b.send("EXITGUEST"), "[SUCCESS]Exit guest.\r\n\r\n" .. PROMPT)
  b.close()
end

T.section("Where guest mode looks for EXITGUEST")
do
  local function inGuest(exitMatch)
    local b = bench({ exitMatch = exitMatch })
    b.ask("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1")
    Local.advance(1100)
    b.ask("TOV SET DEC 001 GUEST")
    return b
  end
  local b = inGuest("write")
  T.eq("at the start of a write: not behind other bytes", b.send("abcEXITGUEST"), "")
  T.eq("at the start of a write", b.send("EXITGUEST"), EXITED)
  b.close()
  b = inGuest("line")
  T.eq("as a whole line: not without its CR", b.send("EXITGUEST"), "")
  T.eq("as a whole line", b.send("\r"), EXITED)
  b.close()
  b = inGuest("never")
  T.eq("or nowhere", b.send("EXITGUEST\r"), "")
  T.truthy("which leaves guest mode on", b.emu.console.guest)
  b.close()
end

T.section("Guest mode that belongs to the client that asked for it")
do
  -- What the reference describes.
  local parameter = '[ERROR]Unknown parameter. Type "HELP" for more reference.'
  local function ported(exitMatch)
    local b = bench({ guestScope = "session", exitMatch = exitMatch })
    b.ask("TOV SET DEC 000 GUEST ON BR 5 BIT 8n1")
    Local.advance(1100)
    return b
  end
  local b = ported()
  local other = b.connect()
  T.eq("entering it prints the echo", b.ask("TOV SET DEC 001 GUEST"), "TOV SET DEC 001 GUEST\r\n")
  T.falsy("the command line is not in guest mode", b.emu.console.guest)
  T.eq("another client keeps the command line", b.ask("TOV GET INVALID", other), line("TOV GET INVALID", parameter))
  T.eq("which the client in guest mode does not read", b.client.received, "TOV SET DEC 001 GUEST\r\n")
  T.eq("what that client sends is not executed", b.ask("TOV SET DEC 001 OUTPUT OFF"), "")
  T.eq("it goes out of the port", b.emu.serialSends[#b.emu.serialSends], {
    kind = "DEC",
    id = 1,
    data = "TOV SET DEC 001 OUTPUT OFF\r",
    guest = true,
  })
  T.eq("the output stayed on", b.emu.decoders[1].output, true)
  T.eq("EXITGUEST from that client ends it", b.ask("EXITGUEST"), EXITED .. "\r\n" .. PROMPT)
  T.eq("and its commands are executed again", b.ask("TOV GET INVALID"), line("TOV GET INVALID", parameter))

  b.ask("TOV SET DEC 001 GUEST")
  local sends = #b.emu.serialSends
  b.client:Close()
  local third = b.connect()
  T.eq("closing its connection ends it too", b.ask("TOV GET INVALID", third), line("TOV GET INVALID", parameter))
  T.eq("with nothing more out of the port", #b.emu.serialSends, sends)
  b.close()

  -- Where guest mode reads whole lines, each client's is its own.
  b = ported("line")
  other = b.connect()
  b.ask("TOV SET DEC 001 GUEST")
  b.ask("TOV SET DEC 002 GUEST", other)
  b.send("EXIT")
  T.eq("the rest of EXITGUEST from another client does not end its guest mode", b.send("GUEST\r", other), "")
  T.eq("it goes out of that client's port", b.emu.serialSends, {
    { kind = "DEC", id = 2, data = "GUEST\r", guest = true },
  })
  T.eq("from the client that began the line it ends its own", b.send("GUEST\r"), EXITED)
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

T.section("A device on a port answers only in guest mode for that port")
do
  local b = bench({
    encoders = { [1] = {} },
    decoders = {
      [1] = { device = "echo" },
      [2] = {
        device = function(bytes)
          return bytes == "ka 01 ff\r" and "a 01 OK01x" or nil
        end,
      },
    },
  })
  local emu = b.emu
  local other = b.connect()
  b.ask("TOV SET DEC 000 GUEST ON BR 5 BIT 8n1")
  Local.advance(1100)
  local verdict = line("TOV SET DEC 001 SENDGUEST HEX 48 65", "[SUCCESS]Set decoder 001 serial guest message success.")
  T.eq("SENDGUEST prints its verdict", b.ask("TOV SET DEC 001 SENDGUEST HEX 48 65"), verdict)
  Local.advance(1000)
  T.eq("and not what the device sends back", b.client.received, verdict)
  T.eq("which is dropped", emu.portReplies, { { kind = "DEC", id = 1, data = "He", heard = false } })

  T.eq("in guest mode", b.ask("TOV SET DEC 001 GUEST"), "TOV SET DEC 001 GUEST\r\n")
  T.eq("the device's answer is not there at once", b.send("PING\r"), "")
  Local.advance(20)
  T.eq("it arrives 20 ms later", b.client.received, "PING\r")
  T.eq("on every connection", other.received:sub(-5), "PING\r")
  T.eq("and is heard", emu.portReplies[2].heard, true)
  b.client.received = ""
  emu:fromPort("DEC", 2, "a 02 OK00x")
  T.eq("another port's bytes are dropped", b.client.received, "")
  emu:fromPort("DEC", 1, "\255\0A")
  Local.advance(20)
  T.eq("a 0xFF from the port arrives as it is, not doubled", b.client.received, "\255\0A")
  T.eq("EXITGUEST ends guest mode as before", b.send("EXITGUEST"), EXITED)
  Local.advance(1000)
  T.eq("and nothing comes after it", b.client.received, EXITED)

  b.ask("\r")
  b.ask("TOV SET DEC 002 GUEST")
  b.send("ka 01 ff\r")
  Local.advance(20)
  T.eq("a scripted device answers what it knows", b.client.received, "a 01 OK01x")
  b.send("kf 01 ff\r")
  Local.advance(1000)
  T.eq("and nothing to the rest", b.client.received, "")
  b.send("EXITGUEST")
  b.close()

  local read = {}
  b = bench({
    decoders = {
      [1] = {
        device = function(bytes)
          read[#read + 1] = bytes
        end,
      },
    },
  })
  b.ask("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1")
  Local.advance(1100)
  for _ = 1, 2 do
    b.ask("TOV SET DEC 001 GUEST")
    b.send("PWR?\r")
    b.send("EXIT")
    b.send("GUEST")
    b.ask("\r")
  end
  T.eq(
    "the device reads EXITGUEST too, in front of the next turn's bytes",
    table.concat(read),
    "PWR?\rEXITGUESTPWR?\rEXITGUEST"
  )
  b.close()

  b = bench({ guestScope = "session", decoders = { [1] = { device = "echo" } } })
  other = b.connect()
  b.ask("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1")
  Local.advance(1100)
  b.ask("TOV SET DEC 001 GUEST")
  other.received = ""
  b.send("PING\r")
  Local.advance(20)
  T.eq("in a client's own guest mode that client hears it", b.client.received, "PING\r")
  T.eq("and no other", other.received, "")
  b.close()
end

T.section("Timing")
do
  local b = bench({ promptDelayMs = 300 })
  local status = b.reads("TOV GET STATUS\r")
  T.eq("a block arrives without its prompt", { #status, status[1]:sub(-(#RULE + 2)) }, { 1, RULE .. "\r\n" })
  -- The block was read 5 ms after it was asked for, and 20 ms have passed.
  Local.advance(284)
  T.eq("which is not there 299 ms after it", #b.client.got, 1)
  Local.advance(1)
  T.eq("and trails it by 300 ms, behind an empty line", b.client.got[2], "\r\n" .. PROMPT)
  T.eq(
    "a one-line reply's prompt does not",
    b.reads("TOV GET GPIO 1 LEVEL\r"),
    { line("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1.") }
  )
  b.close()

  -- A command line runs one command at a time.
  b = bench({ statusDelayMs = 500 })
  local other = b.connect()
  b.client.received = ""
  b.type("TOV GET STATUS\r")
  T.eq("what is typed is echoed at once", b.client.received, "TOV GET STATUS\r\n")
  b.type("TOV GET GPIO 1 LEVEL\r", other)
  T.eq("but not while a command is being answered", b.client.received, "TOV GET STATUS\r\n")
  Local.advance(500)
  T.eq(
    "whose answer comes first",
    b.client.received,
    block("TOV GET STATUS", b.emu:statusBlock())
      .. line("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1.")
  )
  b.close()

  b = bench()
  local pairs16 = "TOV SET DEC 001 IR SEND 0000 006D 0000 0010" .. string.rep(" 0016 0016", 16)
  local pairs17 = "TOV SET DEC 001 IR SEND 0000 006D 0000 0011" .. string.rep(" 0016 0016", 17)
  T.eq(
    "16 burst pairs are answered at once",
    b.reads(pairs16 .. "\r"),
    { line(pairs16, "[SUCCESS]Send IR data to decoder 001 done.") }
  )
  T.eq("17 are not", b.ask(pairs17), pairs17 .. "\r\n")
  Local.advance(2900)
  T.eq("not for close to 3 s", b.client.received, pairs17 .. "\r\n")
  Local.advance(200)
  T.eq("and then are", b.client.received, line(pairs17, "[SUCCESS]Send IR data to decoder 001 done."))
  b.close()

  b = bench({ longIrDelayMs = 500 })
  T.eq("or as late as a test says", b.ask(pairs17), pairs17 .. "\r\n")
  Local.advance(500)
  T.contains("and no later", b.client.received, "[SUCCESS]")
  b.close()

  b = bench({ answerDelayMs = 200 })
  T.eq(
    "an answer that takes its time leaves the echo waiting for it",
    b.ask("TOV GET GPIO 1 LEVEL"),
    "TOV GET GPIO 1 LEVEL\r\n"
  )
  Local.advance(200)
  T.eq("and then arrives", b.client.received, line("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  b.close()
end

T.finish()
