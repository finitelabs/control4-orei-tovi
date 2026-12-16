-- Pins the controller connection: configuration states, reconnect with backoff,
-- and an unresponsive controller. Then what an X4UH-CB on firmware 1.10.03 does,
-- as the emulator does it by default: its greeting and Telnet options, a bare CR
-- answered CR LF and a prompt, every command echoed (in pieces too), a prompt
-- that trails its block by 300 ms, another connection's commands and their
-- output in the stream, a connection closed on EXITGUEST at a normal prompt (so
-- it must never be sent to one, and what happens when it is), and a command line
-- left in guest mode, which greets, answers nothing, and answers EXITGUEST with
-- no prompt: the driver sends it one CR and then EXITGUEST alone, and is
-- connected within seconds. Once sent, EXITGUEST is not sent that early again
-- for ten minutes unless the connection bore it out, and after one that reached
-- a normal prompt or went unanswered, not even then: leaving guest mode later
-- in those ten minutes does not bring it back. Guest mode entered while the
-- driver is connected costs it that connection first, for EXITGUEST never goes
-- to a connection whose CR has been answered. Then what a controller might do
-- differently: no echo and no greeting, a greeting that is only a prompt, a
-- reply with no empty line before the prompt, no prompt for a bare CR (with a
-- slow status, and with another client on its command line), slow answers,
-- guest mode that looks for EXITGUEST elsewhere or cannot be left at all,
-- guest mode that stays with the client that asked for it, and a command line
-- that prompts but executes nothing. And serial control through the
-- controller's rear RS-232 port, and the operator actions.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_connection.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local
local log = require("lib.logging")

--- How many writes, over every connection so far, carried EXITGUEST.
local function exitsSent(net)
  local count = 0
  for _, client in ipairs(net.clients) do
    for _, data in ipairs(client.written) do
      if data:find("EXITGUEST", 1, true) then
        count = count + 1
      end
    end
  end
  return count
end

--- How many times EXITGUEST has reached a normal prompt, where a real
--- controller hangs up on it.
local function exitsAtPrompt(emu)
  local count = 0
  for _, line in ipairs(emu.log) do
    if line:upper():find("EXITGUEST", 1, true) then
      count = count + 1
    end
  end
  return count
end

--- How many times an event has fired since the records were last reset.
local function fired(name)
  local count = 0
  for _, event in ipairs(Local.events) do
    if event == name then
      count = count + 1
    end
  end
  return count
end

--- Ten minutes: how long EXITGUEST, once sent, is not sent on one unanswered CR
--- again, unless the connection it was sent on answered it alone and then
--- answered a command, none of an earlier one's ten minutes being left.
local TEN_MINUTES = 10 * 60 * 1000

--- Reconnects, and forgets the events the reconnect itself fired.
local function reconnect()
  ExecuteCommand("LUA_ACTION", { ACTION = "Reconnect" })
  Local.resetRecords()
end

--- Switches a decoder's video from outside the driver, the way the status block
--- shows it: as the whole route of a decoder with no video pin.
--- @param emu table The emulator.
--- @param id integer The decoder id.
--- @param encoder integer The encoder id.
local function switchElsewhere(emu, id, encoder)
  emu:switch(id, 0, "VIDEO")
  emu:switch(id, encoder, "ALL")
end

--- Runs fn with logging on and returns what it printed. An error in fn is
--- raised again: swallowed, it would skip the assertions behind it unseen.
local function logged(fn)
  log:setLogMode("Print")
  local ok, err, output = T.capture(fn)
  log:setLogMode("")
  if not ok then
    error(err, 0)
  end
  return output
end

T.section("Not configured")
local h = Fixtures.boot({ properties = { ["IP Address"] = "" }, connect = false })
do
  Local.advance(1000)
  T.eq("asks for the address", Properties["Driver Status"], "Enter the controller's IP address")
  T.eq("no socket opened", #h.net.clients, 0)
  T.eq("controller offline variable", Variables["Controller Online"], "0")
end

T.section("Refused, then reachable")
do
  h.net.refuse = true
  Properties["IP Address"] = " 192.168.6.100 "
  OnPropertyChanged("IP Address")
  Local.advance(100)
  T.contains("reports the failure", Properties["Driver Status"], "Disconnected: Connection refused")
  local attempts = #h.net.clients
  Local.advance(1000)
  T.eq("waits before retrying", #h.net.clients, attempts)
  h.net.refuse = false
  Local.advance(10 * 1000)
  T.eq("connected", Properties["Driver Status"], "Connected")
  T.eq("address trimmed", h.net.current().host, "192.168.6.100")
  T.eq("telnet port", h.net.current().port, 23)
  T.truthy("connected event", Local.fired("Controller Connected"))
  T.eq("conditional", TC.CONTROLLER_CONNECTED("CONTROLLER_CONNECTED", { VALUE = "Connected" }), true)
end

T.section("An address nothing answers on")
do
  h.net.silent = true
  h.net.current():drop()
  Local.advance(20 * 1000)
  T.contains("is given up", Properties["Driver Status"], "Connection timed out")
  local attempts = #h.net.clients
  Local.advance(60 * 1000)
  T.check("and tried again", #h.net.clients > attempts, #h.net.clients - attempts .. " more")
  h.net.silent = false
  Local.advance(60 * 1000)
  T.eq("until something does", Properties["Driver Status"], "Connected")
end

T.section("Controller drops the connection")
do
  Local.resetRecords()
  h.net.current():drop()
  Local.advance(10)
  T.truthy("disconnected event", Local.fired("Controller Disconnected"))
  T.eq("variable", Variables["Controller Online"], "0")
  T.contains("status", Properties["Driver Status"], "retrying")
  Local.advance(5000)
  T.eq("reconnected", Properties["Driver Status"], "Connected")
  T.eq("variable back", Variables["Controller Online"], "1")
end

T.section("Unresponsive controller")
do
  Local.resetRecords()
  -- Accepts the socket but never answers, not even with a banner prompt.
  h.emu.unresponsive = true
  h.emu.banner = false
  Local.advance(2 * 60 * 1000)
  T.truthy("gave up on the session", Local.fired("Controller Disconnected"))
  local status = Properties["Driver Status"]
  T.check("keeps the reason visible", status:find("The controller is not answering commands", 1, true) ~= nil, status)
  T.check("and keeps trying", status:find("retrying", 1, true) or status:find("Reconnecting", 1, true), status)
  h.emu.unresponsive = false
  h.emu.banner = true
  Local.advance(2 * 60 * 1000)
  T.eq("recovered", Properties["Driver Status"], "Connected")
end

T.section("The greeting, and the bare CR that follows it")
do
  switchElsewhere(h.emu, 1, 1)
  local output = logged(function()
    reconnect()
    Local.advance(2000)
  end)
  local client = h.net.current()
  T.eq("the Telnet options in front of the greeting are refused", client.negotiation, {
    "\255\254\3\255\254\1\255\252\0",
  })
  T.eq("nothing is sent until it has arrived, and then a bare CR", client.written[1], "\r")
  T.eq("which is answered CR LF and a prompt: connected", Properties["Driver Status"], "Connected")
  T.excludes("on that prompt, not on the status request", output, "carriage return")
  T.eq("the first command is the status poll", client.written[2], "TOV GET STATUS\r")
  T.eq("whose echoed reply is read", Local.source(1), "1")
  T.excludes("and no greeting is taken for a reply", output, "Unexpected reply")
  T.excludes("or for output nobody asked for", output, "did not ask for")

  -- A controller's greeting came 75 to 340 ms after the connection opened, and
  -- the driver waits for 300 ms of quiet. One that comes later lands behind the CR.
  for _, delay in ipairs({ 250, 400, 1200 }) do
    local case = delay .. " ms: "
    h.emu.bannerDelayMs = delay
    switchElsewhere(h.emu, 1, delay == 400 and 1 or 2)
    output = logged(function()
      reconnect()
      Local.advance(4000)
    end)
    T.eq(case .. "connected", Properties["Driver Status"], "Connected")
    T.eq(case .. "having opened with one bare CR", { h.net.current().written[1], h.net.current().written[2] }, {
      "\r",
      "TOV GET STATUS\r",
    })
    T.eq(case .. "commands are executed", Local.source(1), delay == 400 and "1" or "2")
    T.excludes(case .. "the greeting is not taken for a reply", output, "Unexpected reply")
    T.excludes(case .. "or for output nobody asked for", output, "did not ask for")
    T.excludes(case .. "and the CR's prompt is found behind it", output, "carriage return")
  end
  h.emu.bannerDelayMs = 0
end

T.section("An echo that arrives in pieces, and a prompt that trails its block")
do
  -- As a controller sends them: the echo over several reads, the last of them
  -- with the start of the reply, and the prompt 300 ms after a block.
  h.emu.echo = "fragments"
  h.emu.promptDelayMs = 300
  switchElsewhere(h.emu, 1, 1)
  local output = logged(function()
    reconnect()
    Local.advance(4000)
    T.eq("connected", Properties["Driver Status"], "Connected")
    T.eq("the status is read", Local.source(1), "1")
    ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
    Local.advance(500)
    T.eq("a route is made", h.emu.decoders[1].routes.video, 2)
    T.eq("and its success is taken for one", Local.source(1), "2")
    switchElsewhere(h.emu, 1, 1)
    Local.advance(60 * 1000)
    T.eq("polls go on reading", Local.source(1), "1")
  end)
  local _, _, printed = T.capture(function()
    ExecuteCommand("Send Raw Command", { Command = "TOV GET DEC 999 STATUS" })
    ExecuteCommand("Send Raw Command", { Command = "TOV GET GPIO 1 LEVEL" })
    Local.advance(500)
  end)
  T.contains("an error is its own command's", printed, "TOV GET DEC 999 STATUS -> [ERROR] Decoder 999 does not exist.")
  T.contains("and a reply is printed without its echo", printed, "TOV GET GPIO 1 LEVEL ->")
  T.contains("word for word", printed, "[SUCCESS]Get GPIO 01 real input level 1.")
  local _, echoes = printed:gsub("TOV GET GPIO 1 LEVEL", "")
  T.eq("the command once, not twice", echoes, 1)
  local sentFrom = #h.emu.log
  local _, _, spaced = T.capture(function()
    ExecuteCommand("Send Raw Command", { Command = "  TOV GET GPIO 1 LEVEL  " })
    Local.advance(500)
  end)
  T.eq("a command typed with spaces around it goes out without them", h.emu.log[sentFrom + 1], "TOV GET GPIO 1 LEVEL")
  T.contains("a command typed with spaces around it is printed trimmed", spaced, "[PRINT]: TOV GET GPIO 1 LEVEL ->")
  T.contains("with its reply", spaced, "[SUCCESS]Get GPIO 01 real input level 1.")
  local _, spacedEchoes = spaced:gsub("TOV GET GPIO 1 LEVEL", "")
  T.eq("and without its echo", spacedEchoes, 1)
  T.excludes("no reply is taken for another command's", output, "Unexpected reply")
  T.excludes("none is left over", output, "did not ask for")
  T.excludes("and none times out", output, "did not answer")
  T.falsy("on the one connection", Local.fired("Controller Disconnected"))
  h.emu.echo = true
  h.emu.promptDelayMs = 0
end

T.section("Another connection's commands in the stream")
do
  -- A controller sends every connection the echo and the output of every
  -- other's commands, and runs them one after another.
  reconnect()
  Local.advance(2000)
  local other = h.net.connect()
  Local.advance(100)
  local chatter = C4:SetTimer(3700, function()
    other:Write("TOV GET STATUS\r")
    other:Write("TOV GET DEC 002 STATUS\r")
    other:Write("TOV GET GPIO 1 LEVEL\r")
  end, true)
  switchElsewhere(h.emu, 1, 2)
  local output = logged(function()
    Local.advance(60 * 1000)
  end)
  T.eq("the driver stays connected", { Properties["Driver Status"], Local.fired("Controller Disconnected") }, {
    "Connected",
    false,
  })
  T.eq("its polls are still read", Local.source(1), "2")
  local _, warnings = output:gsub("did not ask for", "")
  T.eq("and it says once what is in the way", warnings, 1)
  T.contains("with what to do about it", output, "its command line is shared")
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1000", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  Local.advance(500)
  T.eq("a route is still made", h.emu.decoders[1].routes.video, 1)
  -- What the other connection asked for can reach a new one ahead of its greeting.
  h.emu.bannerDelayMs = 340
  reconnect()
  Local.advance(100)
  other:Write("TOV GET DEC 002 STATUS\r")
  Local.advance(250)
  T.eq("nothing is sent while that and the greeting are arriving", h.net.current().written, {})
  Local.advance(9650)
  T.eq("a connection made meanwhile comes up", Properties["Driver Status"], "Connected")
  T.eq("and reads its own polls", Local.source(1), "1")
  h.emu.bannerDelayMs = 0
  chatter:Cancel()

  -- As a controller sent it: two blocks another connection asked for, each in a
  -- read of its own, ahead of the echo and reply of the command just sent.
  h.net.separateReads = true
  other:Write("TOV GET STATUS\r")
  other:Write("TOV GET DEC 002 STATUS\r")
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  Local.advance(500)
  T.eq("the route is made all the same", h.emu.decoders[1].routes.video, 2)
  switchElsewhere(h.emu, 2, 1)
  Local.advance(30 * 1000)
  T.eq("the driver is still connected", { Properties["Driver Status"], Local.fired("Controller Disconnected") }, {
    "Connected",
    false,
  })
  T.eq("and its polls are read again", { Local.source(1), Local.source(2) }, { "2", "1" })
  h.net.separateReads = false
  other:Close()
  switchElsewhere(h.emu, 2, 0)
  Local.advance(11 * 1000)
end

T.section("A server that echoes nothing and sends no greeting")
do
  -- What the API reference shows.
  h.emu.echo = false
  h.emu.banner = false
  ExecuteCommand("LUA_ACTION", { ACTION = "Reconnect" })
  Local.advance(3000)
  T.eq("connected", Properties["Driver Status"], "Connected")
  switchElsewhere(h.emu, 1, 1)
  Local.advance(11 * 1000)
  T.eq("the status is read without an echo in front of it", Local.source(1), "1")
  switchElsewhere(h.emu, 1, 2)
  Local.advance(11 * 1000)
  T.eq("still parses status", Local.source(1), "2")
  h.emu.echo = true
  h.emu.banner = true
end

T.section("The ordinary connect")
do
  -- An X4UH-CB closes the connection that sends EXITGUEST at a normal prompt, so
  -- whatever a controller would do with it there, it must not be sent there.
  local before = exitsSent(h.net)
  for _, exitAtPrompt in ipairs({ "close", "success", "error", "silent" }) do
    h.emu.exitAtPrompt = exitAtPrompt
    switchElsewhere(h.emu, 1, 1)
    reconnect()
    Local.advance(2000)
    T.eq(exitAtPrompt .. ": connected", Properties["Driver Status"], "Connected")
    T.truthy(exitAtPrompt .. ": and says so", Local.fired("Controller Connected"))
    T.eq(exitAtPrompt .. ": opens with a bare CR", h.net.current().written[1], "\r")
    T.eq(exitAtPrompt .. ": commands are executed", Local.source(1), "1")
    switchElsewhere(h.emu, 1, 2)
    Local.advance(60 * 1000)
    T.eq(exitAtPrompt .. ": and keep being", Local.source(1), "2")
    T.falsy(exitAtPrompt .. ": on the same connection", Local.fired("Controller Disconnected"))
  end
  T.eq("EXITGUEST was never sent", exitsSent(h.net), before)
  h.emu.exitAtPrompt = "close"
end

T.section("EXITGUEST that does reach a normal prompt")
do
  -- A controller that greets a connection and then reads nothing for 5.5 s. To
  -- the driver that is a command line in guest mode, but this one is at its
  -- prompt when EXITGUEST arrives: it echoes it, and once the CR that ends the
  -- line follows, prints an empty line and a prompt and closes the connection.
  local atPrompt = exitsAtPrompt(h.emu)
  local before = exitsSent(h.net)
  switchElsewhere(h.emu, 1, 1)
  h.emu.unresponsive = true
  local clients, client
  local output = logged(function()
    reconnect()
    Local.advance(5500)
    h.emu.unresponsive = false
    clients = #h.net.clients
    client = h.net.current()
    Local.advance(500)
    T.eq("it is sent EXITGUEST, alone, once its CR has drawn nothing", client.written, { "\r", "EXITGUEST" })
    T.eq("which is nothing to a prompt until its line ends", { exitsAtPrompt(h.emu) - atPrompt, client.open }, {
      0,
      true,
    })
    Local.advance(1000)
    T.eq("the CR that ends it follows a second later", { client.written[3], #client.written }, { "\r", 3 })
    T.eq("and it lands there", exitsAtPrompt(h.emu) - atPrompt, 1)
    T.falsy("the connection is closed on the driver", client.open)
    Local.advance(1500)
    T.eq("which waits two seconds, not the minute a dead connection earns", #h.net.clients, clients)
    Local.advance(1500)
  end)
  T.contains("and says what it was", output, "closed within 5 s of the controller being asked to leave guest mode")
  T.eq("it comes straight back", #h.net.clients, clients + 1)
  T.eq("and connects", Properties["Driver Status"], "Connected")
  T.eq("to a command line that works", Local.source(1), "1")
  T.eq("having sent EXITGUEST once", exitsSent(h.net) - before, 1)
  Local.resetRecords()
  switchElsewhere(h.emu, 1, 2)
  Local.advance(60 * 1000)
  T.eq("and not again", { exitsSent(h.net) - before, Local.source(1) }, { 1, "2" })
  T.falsy("on a connection that stays up", Local.fired("Controller Disconnected"))

  -- The same controller, slow again on the next connection.
  h.emu.unresponsive = true
  reconnect()
  Local.advance(5500)
  h.emu.unresponsive = false
  Local.advance(30 * 1000)
  T.eq("for ten minutes a connection found that way is asked for its status instead", {
    h.net.current().written[2],
    exitsSent(h.net) - before,
  }, { "TOV GET STATUS\r", 1 })
  T.eq("and connects on it", Properties["Driver Status"], "Connected")
  Local.advance(TEN_MINUTES)
end

T.section("EXITGUEST that reached a normal prompt, and then guest mode, inside ten minutes")
do
  -- A command line that loses the first CR of every connection and is at its
  -- prompt for what follows. A minute in, another client leaves it in guest
  -- mode, which the driver leaves; four minutes later the connection drops.
  local atPrompt = exitsAtPrompt(h.emu)
  local before = exitsSent(h.net)
  local receive = h.emu.receive
  local lost = {}
  h.emu.receive = function(self, data)
    local client = self.writer
    if client and data == "\r" and not lost[client] then
      lost[client] = true
      if not self.console.guest then
        return
      end
    end
    return receive(self, data)
  end
  switchElsewhere(h.emu, 1, 1)
  local began = Local.now()
  local clients = #h.net.clients
  reconnect()
  Local.advance(20 * 1000)
  T.eq("EXITGUEST on the first connection's unanswered CR finds a prompt, and the next connects on its status", {
    exitsSent(h.net) - before,
    exitsAtPrompt(h.emu) - atPrompt,
    #h.net.clients - clients,
    h.net.current().written[2],
    Properties["Driver Status"],
    Local.source(1),
  }, { 1, 1, 2, "TOV GET STATUS\r", "Connected", "1" })
  Local.advance(began + 60 * 1000 - Local.now())
  h.emu.decoders[1].guest = { enabled = true, baudIndex = 5, bits = "8n1" }
  local other = h.net.connect()
  Local.advance(100)
  other:Write("TOV SET DEC 001 GUEST\r")
  other:Close()
  T.truthy("a minute in, the command line is left in guest mode", h.emu.console.guest)
  switchElsewhere(h.emu, 1, 2)
  Local.advance(began + 240 * 1000 - Local.now())
  T.eq("which the driver leaves from its next connection, after two rounds and a CR", {
    h.emu.console.guest == nil,
    exitsSent(h.net) - before,
    exitsAtPrompt(h.emu) - atPrompt,
    h.net.current().written[2],
    Properties["Driver Status"],
    Local.source(1),
  }, { true, 2, 1, "TOV GET STATUS\r", "Connected", "2" })
  h.emu.decoders[1].guest = { enabled = false, baudIndex = 9, bits = "8n1" }
  Local.advance(began + 300 * 1000 - Local.now())
  switchElsewhere(h.emu, 1, 1)
  h.net.current():drop()
  Local.advance(20 * 1000)
  T.eq("five minutes in, a connection that loses its CR again is asked for its status, not sent EXITGUEST", {
    h.net.current().written[2],
    exitsSent(h.net) - before,
    exitsAtPrompt(h.emu) - atPrompt,
    Properties["Driver Status"],
    Local.source(1),
  }, { "TOV GET STATUS\r", 2, 1, "Connected", "1" })
  -- And so on for the rest of the ten minutes, however often the connection drops.
  for _ = 1, 14 do
    h.net.current():drop()
    Local.advance(20 * 1000)
  end
  T.eq("EXITGUEST reached a normal prompt once in ten minutes", {
    (Local.now() - began) / 1000,
    exitsSent(h.net) - before,
    exitsAtPrompt(h.emu) - atPrompt,
    Properties["Driver Status"],
  }, { 600, 2, 1, "Connected" })
  h.emu.receive = nil
  other:Close()
  Local.advance(TEN_MINUTES)
end

T.section("A command line that prints another CR LF before the prompt for a CR")
do
  h.emu.blankPrefix = "\r\n"
  switchElsewhere(h.emu, 1, 1)
  local output = logged(function()
    reconnect()
    Local.advance(2000)
  end)
  T.eq("connected", Properties["Driver Status"], "Connected")
  T.excludes("on the CR's prompt, not the status request", output, "carriage return")
  T.eq("commands are executed", Local.source(1), "1")
  h.emu.blankPrefix = ""
end

T.section("A greeting that is only a prompt")
do
  -- All the API reference has a connection start with.
  h.emu.banner = "prompt"
  switchElsewhere(h.emu, 1, 2)
  local before = exitsSent(h.net)
  local output = logged(function()
    reconnect()
    Local.advance(2000)
  end)
  T.eq("connected", Properties["Driver Status"], "Connected")
  T.eq("having opened with a bare CR", h.net.current().written[1], "\r")
  T.excludes("on the CR's prompt, not the status request", output, "carriage return")
  T.eq("commands are executed", Local.source(1), "2")
  T.eq("without EXITGUEST", exitsSent(h.net), before)
  h.emu.banner = true
end

T.section("An empty line between a reply and the prompt, or none")
do
  -- The API reference's examples have the empty line; the one session it gives
  -- as captured from a controller has the prompt on the next line.
  for _, blank in ipairs({ true, false }) do
    local case = blank and "an empty line" or "no empty line"
    h.emu.blankBeforePrompt = blank
    switchElsewhere(h.emu, 1, 1)
    reconnect()
    Local.advance(2000)
    T.eq(case .. ": connected", Properties["Driver Status"], "Connected")
    T.eq(case .. ": the status is read", Local.source(1), "1")
    ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
    Local.advance(500)
    T.eq(case .. ": a success is taken for one", Local.source(1), "2")
    local _, _, output = T.capture(function()
      ExecuteCommand("Send Raw Command", { Command = "TOV SET DEC 001 OUTPUT MUTE OFF" })
      ExecuteCommand("Send Raw Command", { Command = "TOV GET DEC 999 STATUS" })
      Local.advance(500)
    end)
    T.contains(case .. ": a reply is printed", output, "[SUCCESS]Set decoder 001 output mute off.")
    T.contains(
      case .. ": and an error is its own command's",
      output,
      "TOV GET DEC 999 STATUS -> [ERROR] Decoder 999 does not exist."
    )
    Local.advance(60 * 1000)
    T.falsy(case .. ": on the one connection", Local.fired("Controller Disconnected"))
  end
  h.emu.blankBeforePrompt = true
end

T.section("A controller that answers commands but not a bare CR")
do
  -- An X4UH-CB answers one. Firmware that does not must still connect.
  h.emu.answerBlank = false
  switchElsewhere(h.emu, 1, 1)
  local before = exitsSent(h.net)
  reconnect()
  Local.advance(10 * 1000)
  T.contains("takes longer", Properties["Driver Status"], "Connecting")
  Local.advance(2000)
  T.eq("but connects", Properties["Driver Status"], "Connected")
  T.eq("commands are executed", Local.source(1), "1")
  switchElsewhere(h.emu, 1, 2)
  Local.advance(60 * 1000)
  T.eq("and keep being", Local.source(1), "2")
  T.falsy("on the same connection", Local.fired("Controller Disconnected"))

  -- And takes seven seconds over its status, as a large system might.
  h.emu.statusDelayMs = 7000
  switchElsewhere(h.emu, 1, 1)
  reconnect()
  Local.advance(45 * 1000)
  T.eq("a slow status reply is waited for", Properties["Driver Status"], "Connected")
  T.eq("and commands are executed", Local.source(1), "1")
  T.falsy("on the same connection", Local.fired("Controller Disconnected"))
  T.eq("without EXITGUEST", exitsSent(h.net), before)
  h.emu.statusDelayMs = nil
  -- Let the replies still on their way arrive.
  Local.advance(8000)

  -- And has another client asking for its status every four seconds, so its
  -- command line is never quiet for the five the driver would like.
  local other = h.net.connect()
  Local.advance(100)
  local chatter = C4:SetTimer(4000, function()
    other:Write("TOV GET STATUS\r")
  end, true)
  local output = logged(function()
    reconnect()
    Local.advance(30 * 1000)
  end)
  T.eq("a command line that is never quiet still connects", Properties["Driver Status"], "Connected")
  T.contains("and the log says what is in the way", output, "its command line has not gone quiet")
  T.eq("without EXITGUEST", exitsSent(h.net), before)
  chatter:Cancel()
  other:Close()
  h.emu.answerBlank = true
  reconnect()
  Local.advance(5000)
end

T.section("A command line left in guest mode")
do
  -- Guest mode outlives the connection that asked for it, and a controller in
  -- guest mode still greets a new connection with a prompt. An X4UH-CB finds
  -- EXITGUEST anywhere in what it is sent; other firmware may look elsewhere, so
  -- each way has to work.
  local atPrompt = exitsAtPrompt(h.emu)

  -- As a controller does it, another client having entered guest mode and gone.
  h.emu.decoders[1].guest = { enabled = true, baudIndex = 5, bits = "8n1" }
  local other = h.net.connect()
  Local.advance(100)
  other:Write("TOV SET DEC 001 GUEST\r")
  other:Close()
  T.truthy("the command line is in guest mode", h.emu.console.guest)
  switchElsewhere(h.emu, 1, 2)
  local sent = exitsSent(h.net)
  local sends = #h.emu.serialSends
  local output = logged(function()
    reconnect()
    Local.advance(5500)
    T.falsy("its greeting is not taken for a working controller", Local.fired("Controller Connected"))
    T.eq("nor is EXITGUEST sent while the CR might still be answered", h.net.current().written, { "\r" })
    Local.advance(1500)
  end)
  T.falsy("the driver leaves guest mode", h.emu.console.guest)
  T.eq("and is connected within seven seconds", { Properties["Driver Status"], Local.fired("Controller Connected") }, {
    "Connected",
    true,
  })
  local written = h.net.current().written
  T.eq("on a CR, EXITGUEST alone, and a CR behind its verdict", { written[1], written[2], written[3], written[4] }, {
    "\r",
    "EXITGUEST",
    "\r",
    "TOV GET STATUS\r",
  })
  T.contains(
    "a verdict that has no prompt after it",
    output,
    "was not answering until it was sent EXITGUEST, which it answered '[SUCCESS]Exit guest.'"
  )
  T.eq("commands are executed", Local.source(1), "2")
  T.eq("one CR went out of the port, and nothing else", {
    #h.emu.serialSends - sends,
    h.emu.serialSends[#h.emu.serialSends].data,
    h.emu.serialSends[#h.emu.serialSends].guest,
  }, { 1, "\r", true })
  T.eq("having asked once, and never at a normal prompt", { exitsSent(h.net) - sent, exitsAtPrompt(h.emu) }, {
    1,
    atPrompt,
  })
  h.emu.decoders[1].guest = { enabled = false, baudIndex = 9, bits = "8n1" }

  --- Finds the command line in guest mode on connecting, and leaves it.
  --- @param case string What is different about the controller.
  --- @param early integer How long after the CR's wait it is not connected yet.
  --- @param wait integer How long after the CR's wait it may take to connect.
  --- @param typed string|nil A half-typed line some earlier client left behind.
  local function leave(case, early, wait, typed)
    h.emu.console.guest = { kind = "DEC", id = 1, line = typed }
    switchElsewhere(h.emu, 1, 1)
    local before = exitsSent(h.net)
    reconnect()
    Local.advance(5500)
    T.falsy(
      case .. ": the greeting's prompt is not taken for a working controller",
      Local.fired("Controller Connected")
    )
    T.eq(case .. ": EXITGUEST waits for the CR to have drawn nothing", exitsSent(h.net), before)
    Local.advance(early)
    T.eq(case .. ": then it is sent, and not answered at once", {
      exitsSent(h.net) - before,
      Local.fired("Controller Connected"),
    }, { 1, false })
    Local.advance(wait - early)
    T.falsy(case .. ": the driver leaves guest mode", h.emu.console.guest)
    T.eq(case .. ": connected", Properties["Driver Status"], "Connected")
    T.eq(case .. ": commands are executed", Local.source(1), "1")
    switchElsewhere(h.emu, 1, 2)
    Local.advance(11 * 1000)
    T.eq(case .. ": and keep being", Local.source(1), "2")
    T.falsy(case .. ": on the same connection", Local.fired("Controller Disconnected"))
    T.eq(case .. ": having asked once", exitsSent(h.net) - before, 1)
    T.eq(case .. ": and never at a normal prompt", exitsAtPrompt(h.emu), atPrompt)
  end
  -- Guest mode that finds EXITGUEST where a write starts answers it alone too.
  h.emu.exitMatch = "write"
  leave("write", 200, 1500)
  h.emu.exitMatch = "anywhere"
  -- On a controller that prints no prompt for the CR behind the verdict, the
  -- driver goes on to the status request.
  h.emu.answerBlank = false
  leave("no prompt for a bare CR", 9000, 12 * 1000)
  T.eq("no prompt for a bare CR: connected on its status", h.net.current().written[4], "TOV GET STATUS\r")
  h.emu.answerBlank = true
  -- Guest mode that reads whole lines answers nothing until the CR that ends
  -- the line, a second behind EXITGUEST. A half-typed line some earlier client
  -- left behind goes out of the port with the driver's first CR.
  h.emu.exitMatch = "line"
  leave("line", 1000, 3500, "xb 01 9")
  T.eq("line: on the CR that ended EXITGUEST's line", {
    h.net.current().written[2],
    h.net.current().written[3],
  }, { "EXITGUEST", "\r" })
  h.emu.exitMatch = "anywhere"
  -- A second without a verdict rules EXITGUEST out on one unanswered CR for ten
  -- minutes: it is then sent only after two rounds of CR and status request.
  h.emu.console.guest = { kind = "DEC", id = 1 }
  local before = exitsSent(h.net)
  reconnect()
  Local.advance(50 * 1000)
  T.eq("inside ten minutes it waits for two rounds and a CR", {
    exitsSent(h.net) - before,
    Local.fired("Controller Connected"),
  }, { 0, false })
  Local.advance(9000)
  T.eq("and then leaves guest mode all the same", { exitsSent(h.net) - before, Properties["Driver Status"] }, {
    1,
    "Connected",
  })
  T.eq("still never at a normal prompt", exitsAtPrompt(h.emu), atPrompt)
  Local.advance(TEN_MINUTES)
end

T.section("Reconnecting just after EXITGUEST")
do
  -- The driver closing its own connection is not the controller hanging up, so
  -- nothing is put down to EXITGUEST. But it has been written, and whether it
  -- found guest mode or a prompt that was only slow is not known: for ten
  -- minutes it is not written on one unanswered CR again.
  local atPrompt = exitsAtPrompt(h.emu)
  h.emu.exitMatch = "never"
  h.emu.console.guest = { kind = "DEC", id = 1 }
  local before = exitsSent(h.net)
  reconnect()
  Local.advance(6000)
  T.eq("EXITGUEST is out", exitsSent(h.net) - before, 1)
  reconnect()
  h.emu.exitMatch = "anywhere"
  Local.advance(7000)
  T.eq("the next connection is not sent it as soon, but asked for its status", {
    exitsSent(h.net) - before,
    h.net.current().written[2],
  }, { 1, "TOV GET STATUS\r" })
  Local.advance(52 * 1000)
  T.eq("it is tried again on the next connection, after two rounds and a CR", exitsSent(h.net) - before, 2)
  T.falsy("and leaves guest mode", h.emu.console.guest)
  T.eq("connected", Properties["Driver Status"], "Connected")
  T.eq("never at a normal prompt", exitsAtPrompt(h.emu), atPrompt)
  -- That it worked this time says nothing about the one that went unanswered:
  -- the ten minutes it started are still running, and have started again.
  Local.advance(11 * 1000)
  h.emu.console.guest = { kind = "DEC", id = 1 }
  reconnect()
  Local.advance(7000)
  T.eq("guest mode found again is still not sent it on one unanswered CR", {
    exitsSent(h.net) - before,
    h.net.current().written[2],
  }, { 2, "TOV GET STATUS\r" })
  Local.advance(52 * 1000)
  T.eq("but after two rounds and a CR, as before", { exitsSent(h.net) - before, Properties["Driver Status"] }, {
    3,
    "Connected",
  })
  T.eq("and never at a normal prompt", exitsAtPrompt(h.emu), atPrompt)
  Local.advance(TEN_MINUTES)
end

T.section("Guest mode entered while connected")
do
  -- Another client's doing. The driver's commands stop being answered, and so
  -- does the CR it resynchronizes with. That connection's CR was answered once,
  -- so it is not sent EXITGUEST: the command line may be back at its prompt by
  -- then, where EXITGUEST costs the connection. The driver gives the connection
  -- up instead and leaves guest mode from the next, which is greeted.
  local atPrompt = exitsAtPrompt(h.emu)
  local before = exitsSent(h.net)
  local client = h.net.current()
  local written = #client.written
  h.emu.console.guest = { kind = "DEC", id = 1 }
  switchElsewhere(h.emu, 1, 1)
  Local.resetRecords()
  Local.advance(150 * 1000)
  T.falsy("the driver leaves it", h.emu.console.guest)
  T.eq("and carries on", { Properties["Driver Status"], Local.source(1) }, { "Connected", "1" })
  local onFirst = 0
  for index = written + 1, #client.written do
    if client.written[index]:find("EXITGUEST", 1, true) then
      onFirst = onFirst + 1
    end
  end
  T.eq("not from the connection its commands had been answered on", { onFirst, client.open }, { 0, false })
  T.eq("but from the next, having dropped the first once", {
    fired("Controller Disconnected"),
    fired("Controller Connected"),
    exitsSent(h.net) - before,
  }, { 1, 1, 1 })
  T.eq("without sending EXITGUEST to a normal prompt", exitsAtPrompt(h.emu), atPrompt)
end

T.section("Guest mode that belongs to the client that asked for it")
do
  -- What the API reference describes. Another client's guest mode is then its
  -- own affair: the command line goes on executing for everyone else.
  h.emu.guestScope = "session"
  local other = h.net.connect()
  Local.advance(100)
  local sends = #h.emu.serialSends
  other:Write("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1\r")
  Local.advance(1100)
  other:Write("TOV SET DEC 001 GUEST\r")
  other:Write("PWR ON\r")
  T.truthy("the other client is in guest mode", other.guest)
  T.falsy("and the command line is not", h.emu.console.guest)
  local before = exitsSent(h.net)
  Local.resetRecords()
  switchElsewhere(h.emu, 1, 2)
  Local.advance(60 * 1000)
  T.eq("the driver's commands are executed all along", Local.source(1), "2")
  T.falsy("on the same connection", Local.fired("Controller Disconnected"))
  T.eq("only what the other client typed went out of the port", {
    #h.emu.serialSends - sends,
    h.emu.serialSends[#h.emu.serialSends].data,
  }, { 1, "PWR ON\r" })
  switchElsewhere(h.emu, 1, 1)
  reconnect()
  Local.advance(2000)
  T.eq("a new connection finds a working command line", Properties["Driver Status"], "Connected")
  T.eq("which executes", Local.source(1), "1")
  T.eq("and EXITGUEST is never sent", exitsSent(h.net), before)
  other:Close()
  h.emu.guestScope = "line"
end

T.section("A slow controller")
do
  -- Whatever the controller still owes for the sync must not be taken for the
  -- reply to the first command, however slowly and however split up it arrives,
  -- and EXITGUEST must not be repeated while its answer is on the way.
  h.net.separateReads = true
  local atPrompt = exitsAtPrompt(h.emu)
  local function connect(case, guest)
    -- Let the answers still on their way arrive first: a controller that has
    -- gone into guest mode prints nothing.
    local delay = h.emu.answerDelayMs
    h.emu.answerDelayMs = 0
    Local.advance(4000)
    h.emu.answerDelayMs = delay
    h.emu.console.guest = guest and { kind = "DEC", id = 1 } or nil
    switchElsewhere(h.emu, 1, 1)
    local before = exitsSent(h.net)
    local output = logged(function()
      reconnect()
      Local.advance(90 * 1000)
    end)
    T.eq(case .. ": connected", Properties["Driver Status"], "Connected")
    T.eq(case .. ": the first poll gets its own reply", Local.source(1), "1")
    T.excludes(case .. ": no reply is taken for another command's", output, "Unexpected reply")
    T.excludes(case .. ": none fails on a stray answer", output, "failed")
    T.excludes(case .. ": and none is left over", output, "did not ask for")
    T.falsy(case .. ": on the one connection", Local.fired("Controller Disconnected"))
    T.eq(case .. ": EXITGUEST only to leave guest mode", exitsSent(h.net) - before, guest and 1 or 0)
    T.eq(case .. ": and never at a normal prompt", exitsAtPrompt(h.emu), atPrompt)
    switchElsewhere(h.emu, 1, 2)
    Local.advance(11 * 1000)
  end
  h.emu.answerDelayMs = 900
  for _, exitMatch in ipairs({ "anywhere", "write", "line" }) do
    h.emu.exitMatch = exitMatch
    connect("in guest mode, " .. exitMatch, true)
  end
  h.emu.exitMatch = "anywhere"
  for _, delay in ipairs({ 1500, 3000 }) do
    h.emu.answerDelayMs = delay
    -- Its verdict takes longer than the second EXITGUEST is given alone, so it
    -- comes behind the CR that ends the line.
    Local.advance(TEN_MINUTES)
    connect("in guest mode, " .. delay .. " ms", true)
    -- Which rules EXITGUEST out on one unanswered CR: the next time it is sent
    -- only after two rounds of CR and status request.
    connect("in guest mode again, " .. delay .. " ms", true)
  end
  for _, delay in ipairs({ 500, 1500, 3000 }) do
    h.emu.answerDelayMs = delay
    connect("at a prompt, " .. delay .. " ms", false)
  end
  h.emu.answerDelayMs = 0
  h.net.separateReads = false
  reconnect()
  Local.advance(15 * 1000)
end

T.section("A command line that cannot be taken out of guest mode")
do
  -- The prompt on connect must not pass for a working controller.
  h.emu.exitMatch = "never"
  h.emu.console.guest = { kind = "DEC", id = 1 }
  local output = logged(function()
    reconnect()
    Local.advance(90 * 1000)
  end)
  T.contains("says what is wrong", Properties["Driver Status"], "The controller is not answering commands")
  -- The first 80 characters of the greeting: its rule, and the start of its first line.
  T.contains("and what the controller did send", output, "having sent '" .. string.rep("=", 64) .. " Welcome To X'")
  T.falsy("never reports the controller connected", Local.fired("Controller Connected"))
  T.eq("or online", Variables["Controller Online"], "0")
  local attempts = #h.net.clients
  Local.advance(10 * 60 * 1000)
  T.check("and backs off, having had no answer", #h.net.clients - attempts <= 6, #h.net.clients - attempts)
  h.emu.exitMatch = "anywhere"
  Local.advance(3 * 60 * 1000)
  T.eq("connects once it can be", Properties["Driver Status"], "Connected")
  T.falsy("out of guest mode", h.emu.console.guest)
end

T.section("A command line that prompts but executes nothing")
do
  -- It becomes ready on its prompt and then answers no command. Only an answered
  -- command starts the reconnect delays over.
  h.emu.executes = false
  local output = logged(function()
    reconnect()
    Local.advance(6 * 60 * 1000)
  end)
  local delays = {}
  for delay in output:gmatch("retrying in (%d+) s") do
    delays[#delays + 1] = tonumber(delay)
  end
  T.eq("each reconnect waits longer, a prompt not being an answer", { delays[1], delays[2], delays[3] }, { 2, 4, 8 })
  h.emu.executes = true
  Local.advance(3 * 60 * 1000)
  T.eq("it connects once commands are answered", Properties["Driver Status"], "Connected")
  local clients = #h.net.clients
  h.net.current():drop()
  Local.advance(3000)
  T.eq("and an answered command started the delays over", #h.net.clients, clients + 1)
  Local.advance(5000)
  T.eq("reconnected", Properties["Driver Status"], "Connected")
end

T.section("Changing the address reconnects")
do
  Properties["IP Address"] = "192.168.6.101"
  OnPropertyChanged("IP Address")
  Local.advance(2000)
  T.eq("new host", h.net.current().host, "192.168.6.101")
  T.eq("connected", Properties["Driver Status"], "Connected")
  Properties["Port"] = "8000"
  OnPropertyChanged("Port")
  Local.advance(2000)
  T.eq("new port", h.net.current().port, 8000)
end

T.section("Raw commands")
do
  local before = #h.emu.log
  ExecuteCommand("Send Raw Command", { Command = "TOV SET RESET ALL" })
  ExecuteCommand("Send Raw Command", { Command = "TOV SET NETWORK TELNET OFF" })
  ExecuteCommand("Send Raw Command", { Command = "TOV SET REBOOT NOW" })
  Local.advance(500)
  T.eq("dangerous commands refused", #h.emu.log, before)
  local ok, _, output = T.capture(function()
    ExecuteCommand("Send Raw Command", { Command = "TOV GET DEC 001 STATUS" })
    Local.advance(500)
  end)
  T.truthy("ran", ok)
  T.contains("printed the reply", output, "X4UH-CB Decoder Info")
end

T.section("Serial control method")
do
  -- The controller's rear RS-232 port behind a Control4 serial port.
  table.insert(h.emu.listeners, function(text)
    C4:SetTimer(5, function()
      ReceivedFromSerial(1, text)
    end)
  end)
  function C4:SendToSerial(idBinding, data)
    table.insert(Local.serial, { binding = idBinding, data = data })
    h.emu:receive(data)
  end
  Properties["Control Method"] = "Serial"
  OnPropertyChanged("Control Method")
  Local.advance(1000)
  T.eq("waits for the binding", Properties["Driver Status"], "Bind the Controller RS-232 connection to a serial port")
  T.eq("address hidden", Local.attribs["IP Address"], 1)
  C4:Bind(800, 1, C4:GetDeviceID(), 1, "RS_232")
  OnBindingChanged(1, "RS_232", true, 800, 1)
  Local.advance(3000)
  T.eq("connected over serial", Properties["Driver Status"], "Connected")
  T.eq("opens with a bare CR", Local.serial[1].data, "\r")
  switchElsewhere(h.emu, 2, 1)
  Local.advance(11 * 1000)
  T.eq("polls over serial", Local.source(2), "1")
  -- A slow controller, in guest mode: its late answers are not taken for replies.
  h.emu.answerDelayMs = 1500
  h.emu.console.guest = { kind = "DEC", id = 1 }
  switchElsewhere(h.emu, 2, 2)
  local output = logged(function()
    ExecuteCommand("LUA_ACTION", { ACTION = "Reconnect" })
    Local.advance(90 * 1000)
  end)
  T.eq("a slow one connects too", Properties["Driver Status"], "Connected")
  T.eq("with replies paired to their commands", Local.source(2), "2")
  T.excludes("and none mistaken", output, "Unexpected reply")
  T.excludes("or left over", output, "did not ask for")
  h.emu.answerDelayMs = 0
  Local.advance(11 * 1000)
  C4:Unbind(C4:GetDeviceID(), 1)
  OnBindingChanged(1, "RS_232", false, 800, 1)
  Local.advance(1000)
  T.eq("unbound", Properties["Driver Status"], "Bind the Controller RS-232 connection to a serial port")
  Properties["Control Method"] = "Network"
  OnPropertyChanged("Control Method")
  Local.advance(3000)
  T.eq("back on the network", Properties["Driver Status"], "Connected")
  T.eq("address shown", Local.attribs["IP Address"], 0)
end

T.section("Endpoint report")
do
  local ok, _, output = T.capture(function()
    ExecuteCommand("Print Endpoint Report", {})
  end)
  T.truthy("ran", ok)
  T.contains("lists decoders", output, "Decoder 1 - RX1")
  T.contains("with routes", output, "video from")
end

T.section("Reset Driver")
do
  ExecuteCommand("LUA_ACTION", { ACTION = "Reset_Driver", ["Are You Sure?"] = "No" })
  T.truthy("needs confirmation", Fixtures.bindingId("Decoder 1 IR"))
  Properties["Cloud Monitoring"] = "Disabled"
  Properties["Room Off Action"] = "Leave Connected"
  Properties["Serial Pass-Through"] = "Send Only"
  Properties["Poll Interval (Seconds)"] = "30"
  Properties["Log Mode"] = "Print"
  Properties["Audio Follows Video"] = "No"
  for _, signal in ipairs({ "USB", "IR", "RS-232", "CEC" }) do
    Properties[signal .. " Follows Video"] = "Yes"
  end
  Properties["Automatic Updates"] = "Off"
  local address = Properties["IP Address"]
  ExecuteCommand("LUA_ACTION", { ACTION = "Reset_Driver", ["Are You Sure?"] = "Yes" })
  T.falsy("bindings removed", Fixtures.bindingId("Decoder 1 IR"))
  T.eq("Cloud Monitoring is back on, as at install", Properties["Cloud Monitoring"], "Enabled")
  T.eq("the settings are back to their defaults", {
    Properties["Room Off Action"],
    Properties["Serial Pass-Through"],
    Properties["Poll Interval (Seconds)"],
    Properties["Log Mode"],
  }, { "Turn Off Decoder Output", "Two-Way", "10", "Off" })
  T.eq("only audio follows video again", {
    Properties["Audio Follows Video"],
    Properties["USB Follows Video"],
    Properties["IR Follows Video"],
    Properties["RS-232 Follows Video"],
    Properties["CEC Follows Video"],
  }, { "Yes", "No", "No", "No", "No" })
  T.eq("the controller's firmware is forgotten", Properties["Controller Firmware"], "--")
  T.eq("the address stays", Properties["IP Address"], address)
  T.eq("and so does the update setting every item shares", Properties["Automatic Updates"], "Off")
  Properties["Automatic Updates"] = "On"
  T.eq("the programming lists emptied", Fixtures.listItems("Endpoint is online"), {})
  T.eq("so the endpoint answers nothing", Fixtures.test("Endpoint is online", "Decoder 1 - RX1"), false)
  local variables = {}
  for name, value in pairs(Variables) do
    variables[#variables + 1] = name .. "=" .. value
  end
  table.sort(variables)
  T.eq("and the variables start over", variables, { "Controller Online=0", "Offline Endpoints=0" })
  Local.advance(3000)
  T.eq("reconnected", Properties["Driver Status"], "Connected")
  T.truthy("rediscovered", Fixtures.bindingId("Decoder 1 IR"))
  T.eq("and listed again", Fixtures.listItems("Endpoint is online")[3], "Decoder 1 - RX1")
  T.eq("online", Fixtures.test("Endpoint is online", "Decoder 1 - RX1"), true)
end

T.section("A controller that hangs up when asked to leave guest mode")
do
  -- It leaves guest mode, and closes the connection that asked.
  h.emu.exitInGuest = "close"
  h.emu.console.guest = { kind = "DEC", id = 1 }
  switchElsewhere(h.emu, 1, 1)
  local before = exitsSent(h.net)
  local output = logged(function()
    reconnect()
    Local.advance(70 * 1000)
  end)
  T.contains("is reported", output, "of the controller being asked to leave guest mode")
  T.eq("the driver reconnects", Properties["Driver Status"], "Connected")
  T.eq("and works", Local.source(1), "1")
  T.eq("having asked once", exitsSent(h.net) - before, 1)
  -- Guest mode again. The controller has answered commands since.
  h.emu.console.guest = { kind = "DEC", id = 1 }
  switchElsewhere(h.emu, 1, 2)
  Local.advance(3 * 60 * 1000)
  T.eq("once it has answered commands again, it is asked again", exitsSent(h.net) - before, 2)
  T.falsy("and leaves guest mode", h.emu.console.guest)
  T.eq("connected", Properties["Driver Status"], "Connected")
  T.eq("and working", Local.source(1), "2")

  -- A hang-up on EXITGUEST shows a command line that is reading, so the driver
  -- comes straight back, however long it had been leaving between attempts.
  h.emu.console.guest = { kind = "DEC", id = 1 }
  h.net.refuse = true
  reconnect()
  Local.advance(40 * 1000)
  h.net.refuse = false
  before = exitsSent(h.net)
  for _ = 1, 200 do
    if exitsSent(h.net) > before then
      break
    end
    Local.advance(1000)
  end
  local clients = #h.net.clients
  Local.advance(3000)
  T.eq("a hang-up on EXITGUEST is followed by a prompt reconnect", #h.net.clients, clients + 1)
  Local.advance(5000)
  T.eq("which connects", Properties["Driver Status"], "Connected")

  -- It hangs up and stays in guest mode: asking did not help, so the driver stops.
  h.emu.exitInGuest = "refuse"
  h.emu.console.guest = { kind = "DEC", id = 1 }
  before = exitsSent(h.net)
  Local.advance(5 * 60 * 1000)
  T.eq("a controller that only hangs up is asked once", exitsSent(h.net) - before, 1)
  T.contains(
    "and the status says what is wrong",
    Properties["Driver Status"],
    "The controller is not answering commands"
  )
  reconnect()
  Local.advance(90 * 1000)
  T.eq("reconnecting to the same controller does not change that", exitsSent(h.net) - before, 1)

  -- A different address is a different controller, which has refused nothing:
  -- it is asked on its first unanswered CR, like any that has just been met.
  h.emu.exitInGuest = "success"
  Properties["IP Address"] = "192.168.6.150"
  OnPropertyChanged("IP Address")
  Local.advance(8000)
  T.eq("a controller at a new address is asked, and as soon as any", exitsSent(h.net) - before, 2)
  T.falsy("and leaves guest mode", h.emu.console.guest)
  T.eq("connected", Properties["Driver Status"], "Connected")
end

T.section("Reset Driver forgets a firmware that fixes serial pass-through")
do
  h.emu.firmware = "1.10.01(L)"
  ExecuteCommand("LUA_ACTION", { ACTION = "Refresh_Status" })
  Local.advance(2000)
  T.eq("Serial Pass-Through is hidden on it", Local.attribs["Serial Pass-Through"], 1)
  h.net.refuse = true
  ExecuteCommand("LUA_ACTION", { ACTION = "Reset_Driver", ["Are You Sure?"] = "Yes" })
  Local.advance(1000)
  T.eq("and shown with no controller to ask", Local.attribs["Serial Pass-Through"], 0)
end

T.section("A driver that is being updated or deleted")
do
  h.net.refuse = false
  Local.advance(90 * 1000)
  T.eq("connected", Properties["Driver Status"], "Connected")
  OnDriverDestroyed()
  T.excludes("does not ask for an address it has", Properties["Driver Status"], "Enter the controller's IP address")
  T.eq("and leaves no timer running", next(Timer), nil)
end

T.finish()
