-- Pins the controller connection: configuration states, reconnect with backoff,
-- an unresponsive controller, Telnet echo and banner variations, a greeting that
-- is only a prompt, a reply with and without an empty line before the prompt, a
-- controller that hangs up on EXITGUEST at a normal prompt (so it must never
-- reach one), one that answers commands but not a bare CR (with a slow status,
-- and with another client on its command line), a slow one, a command line that
-- something left in guest mode (wherever guest mode looks for EXITGUEST, and
-- when it cannot be left at all), guest mode that stays with the client that
-- asked for it, a command line that prompts but executes nothing, serial
-- control through the controller's rear RS-232 port, and the operator actions.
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

--- Reconnects, and forgets the events the reconnect itself fired.
local function reconnect()
  ExecuteCommand("LUA_ACTION", { ACTION = "Reconnect" })
  Local.resetRecords()
end

--- Runs fn with logging on and returns what it printed.
local function logged(fn)
  log:setLogMode("Print")
  local _, _, output = T.capture(fn)
  log:setLogMode("")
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

T.section("Echoing server without a banner")
do
  h.emu.echo = true
  h.emu.banner = false
  ExecuteCommand("LUA_ACTION", { ACTION = "Reconnect" })
  Local.advance(3000)
  T.eq("connected", Properties["Driver Status"], "Connected")
  h.emu.decoders[1].routes.video = 2
  Local.advance(11 * 1000)
  T.eq("still parses status with echo", Variables["Decoder 1 Source"], "2")
  h.emu.echo = false
  h.emu.banner = true
end

T.section("The ordinary connect")
do
  -- A real X4UH-CB hung up on a driver that opened with EXITGUEST, so whatever a
  -- controller would do with it at a normal prompt, it must not be sent there.
  local before = exitsSent(h.net)
  for _, exitAtPrompt in ipairs({ "close", "success", "error", "silent" }) do
    h.emu.exitAtPrompt = exitAtPrompt
    h.emu.decoders[1].routes.video = 1
    reconnect()
    Local.advance(2000)
    T.eq(exitAtPrompt .. ": connected", Properties["Driver Status"], "Connected")
    T.truthy(exitAtPrompt .. ": and says so", Local.fired("Controller Connected"))
    T.eq(exitAtPrompt .. ": opens with a bare CR", h.net.current().written[1], "\r")
    T.eq(exitAtPrompt .. ": commands are executed", Variables["Decoder 1 Source"], "1")
    h.emu.decoders[1].routes.video = 2
    Local.advance(60 * 1000)
    T.eq(exitAtPrompt .. ": and keep being", Variables["Decoder 1 Source"], "2")
    T.falsy(exitAtPrompt .. ": on the same connection", Local.fired("Controller Disconnected"))
  end
  T.eq("EXITGUEST was never sent", exitsSent(h.net), before)
  -- From here on the emulator hangs up on EXITGUEST at a normal prompt, as the
  -- real controller did, unless a section says otherwise.
  h.emu.exitAtPrompt = "close"
end

T.section("A command line that prints CR LF before each prompt")
do
  h.emu.blankPrefix = "\r\n"
  h.emu.decoders[1].routes.video = 1
  local output = logged(function()
    reconnect()
    Local.advance(2000)
  end)
  T.eq("connected", Properties["Driver Status"], "Connected")
  T.excludes("on the CR's prompt, not the status request", output, "carriage return")
  T.eq("commands are executed", Variables["Decoder 1 Source"], "1")
  h.emu.blankPrefix = ""
end

T.section("A greeting that is only a prompt")
do
  -- All the API reference has a connection start with.
  h.emu.banner = "prompt"
  h.emu.decoders[1].routes.video = 2
  local before = exitsSent(h.net)
  local output = logged(function()
    reconnect()
    Local.advance(2000)
  end)
  T.eq("connected", Properties["Driver Status"], "Connected")
  T.eq("having opened with a bare CR", h.net.current().written[1], "\r")
  T.excludes("on the CR's prompt, not the status request", output, "carriage return")
  T.eq("commands are executed", Variables["Decoder 1 Source"], "2")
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
    h.emu.decoders[1].routes.video = 1
    reconnect()
    Local.advance(2000)
    T.eq(case .. ": connected", Properties["Driver Status"], "Connected")
    T.eq(case .. ": the status is read", Variables["Decoder 1 Source"], "1")
    ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
    Local.advance(500)
    T.eq(case .. ": a success is taken for one", Variables["Decoder 1 Source"], "2")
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
  -- Not seen on an X4UH-CB either way.
  h.emu.answerBlank = false
  h.emu.decoders[1].routes.video = 1
  local before = exitsSent(h.net)
  reconnect()
  Local.advance(10 * 1000)
  T.contains("takes longer", Properties["Driver Status"], "Connecting")
  Local.advance(2000)
  T.eq("but connects", Properties["Driver Status"], "Connected")
  T.eq("commands are executed", Variables["Decoder 1 Source"], "1")
  h.emu.decoders[1].routes.video = 2
  Local.advance(60 * 1000)
  T.eq("and keep being", Variables["Decoder 1 Source"], "2")
  T.falsy("on the same connection", Local.fired("Controller Disconnected"))

  -- And takes seven seconds over its status, as a large system might. An
  -- earlier build connected to this on the greeting's prompt.
  h.emu.statusDelayMs = 7000
  h.emu.decoders[1].routes.video = 1
  reconnect()
  Local.advance(45 * 1000)
  T.eq("a slow status reply is waited for", Properties["Driver Status"], "Connected")
  T.eq("and commands are executed", Variables["Decoder 1 Source"], "1")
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
  -- guest mode still greets a new connection with a prompt. The API reference
  -- does not say where guest mode looks for EXITGUEST, so each way has to work.
  local atPrompt = exitsAtPrompt(h.emu)
  local function leave(case, wait, typed)
    h.emu.console.guest = { kind = "DEC", id = 1, line = typed }
    h.emu.decoders[1].routes.video = 1
    local before = exitsSent(h.net)
    reconnect()
    Local.advance(50 * 1000)
    T.falsy(
      case .. ": the greeting's prompt is not taken for a working controller",
      Local.fired("Controller Connected")
    )
    T.eq(case .. ": EXITGUEST waits for two rounds of CR and status request, and a CR", exitsSent(h.net), before)
    Local.advance(wait)
    T.falsy(case .. ": the driver leaves guest mode", h.emu.console.guest)
    T.eq(case .. ": connected", Properties["Driver Status"], "Connected")
    T.eq(case .. ": commands are executed", Variables["Decoder 1 Source"], "1")
    h.emu.decoders[1].routes.video = 2
    Local.advance(11 * 1000)
    T.eq(case .. ": and keep being", Variables["Decoder 1 Source"], "2")
    T.falsy(case .. ": on the same connection", Local.fired("Controller Disconnected"))
    T.eq(case .. ": having asked once", exitsSent(h.net) - before, 1)
    T.eq(case .. ": and never at a normal prompt", exitsAtPrompt(h.emu), atPrompt)
  end
  for _, exitMatch in ipairs({ "anywhere", "write", "line" }) do
    h.emu.exitMatch = exitMatch
    -- A half-typed line some earlier client left behind.
    leave(exitMatch, 9000, exitMatch == "line" and "xb 01 9" or nil)
  end
  h.emu.exitMatch = "anywhere"
  -- On a controller that prints no prompt for the CR that follows.
  h.emu.answerBlank = false
  leave("no prompt for a bare CR", 20 * 1000)
  h.emu.answerBlank = true
end

T.section("Reconnecting just after EXITGUEST")
do
  -- The driver closing its own connection is not the controller hanging up.
  h.emu.exitMatch = "never"
  h.emu.console.guest = { kind = "DEC", id = 1 }
  local before = exitsSent(h.net)
  reconnect()
  Local.advance(58 * 1000)
  T.eq("EXITGUEST is out", exitsSent(h.net) - before, 1)
  reconnect()
  h.emu.exitMatch = "anywhere"
  Local.advance(60 * 1000)
  T.eq("it is tried again on the next connection", exitsSent(h.net) - before, 2)
  T.falsy("and leaves guest mode", h.emu.console.guest)
  T.eq("connected", Properties["Driver Status"], "Connected")
end

T.section("Guest mode entered while connected")
do
  -- Another client's doing. The driver's commands stop being answered.
  local atPrompt = exitsAtPrompt(h.emu)
  h.emu.console.guest = { kind = "DEC", id = 1 }
  h.emu.decoders[1].routes.video = 1
  Local.resetRecords()
  Local.advance(2 * 60 * 1000)
  T.falsy("the driver leaves it", h.emu.console.guest)
  T.eq("and carries on", Variables["Decoder 1 Source"], "1")
  T.falsy("without dropping the connection", Local.fired("Controller Disconnected"))
  T.eq("or sending EXITGUEST to a normal prompt", exitsAtPrompt(h.emu), atPrompt)
end

T.section("Guest mode that belongs to the client that asked for it")
do
  -- What the API reference describes. Another client's guest mode is then its
  -- own affair: the command line goes on executing for everyone else.
  h.emu.guestScope = "session"
  local other = h.net.connect()
  Local.advance(100)
  local sends = #h.emu.serialSends
  other:Write("TOV SET DEC 001 GUEST\r")
  other:Write("PWR ON\r")
  T.truthy("the other client is in guest mode", other.guest)
  T.falsy("and the command line is not", h.emu.console.guest)
  local before = exitsSent(h.net)
  Local.resetRecords()
  h.emu.decoders[1].routes.video = 2
  Local.advance(60 * 1000)
  T.eq("the driver's commands are executed all along", Variables["Decoder 1 Source"], "2")
  T.falsy("on the same connection", Local.fired("Controller Disconnected"))
  T.eq("only what the other client typed went out of the port", {
    #h.emu.serialSends - sends,
    h.emu.serialSends[#h.emu.serialSends].data,
  }, { 1, "PWR ON\r" })
  h.emu.decoders[1].routes.video = 1
  reconnect()
  Local.advance(2000)
  T.eq("a new connection finds a working command line", Properties["Driver Status"], "Connected")
  T.eq("which executes", Variables["Decoder 1 Source"], "1")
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
    h.emu.decoders[1].routes.video = 1
    local before = exitsSent(h.net)
    local output = logged(function()
      reconnect()
      Local.advance(90 * 1000)
    end)
    T.eq(case .. ": connected", Properties["Driver Status"], "Connected")
    T.eq(case .. ": the first poll gets its own reply", Variables["Decoder 1 Source"], "1")
    T.excludes(case .. ": no reply is taken for another command's", output, "Unexpected reply")
    T.excludes(case .. ": none fails on a stray answer", output, "failed")
    T.excludes(case .. ": and none is left over", output, "did not ask for")
    T.falsy(case .. ": on the one connection", Local.fired("Controller Disconnected"))
    T.eq(case .. ": EXITGUEST only to leave guest mode", exitsSent(h.net) - before, guest and 1 or 0)
    T.eq(case .. ": and never at a normal prompt", exitsAtPrompt(h.emu), atPrompt)
    h.emu.decoders[1].routes.video = 2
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
    connect("in guest mode, " .. delay .. " ms", true)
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
  T.contains("and what the controller did send", output, "having sent 'Welcome to X4UH-CB X4UH-CB>'")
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
  h.emu.decoders[2].routes.video = 1
  Local.advance(11 * 1000)
  T.eq("polls over serial", Variables["Decoder 2 Source"], "1")
  -- A slow controller, in guest mode: its late answers are not taken for replies.
  h.emu.answerDelayMs = 1500
  h.emu.console.guest = { kind = "DEC", id = 1 }
  h.emu.decoders[2].routes.video = 2
  local output = logged(function()
    ExecuteCommand("LUA_ACTION", { ACTION = "Reconnect" })
    Local.advance(90 * 1000)
  end)
  T.eq("a slow one connects too", Properties["Driver Status"], "Connected")
  T.eq("with replies paired to their commands", Variables["Decoder 2 Source"], "2")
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
  ExecuteCommand("LUA_ACTION", { ACTION = "Reset_Driver", ["Are You Sure?"] = "Yes" })
  T.falsy("bindings removed", Fixtures.bindingId("Decoder 1 IR"))
  T.eq("variables removed", Variables["Decoder 1 Online"], nil)
  Local.advance(3000)
  T.eq("reconnected", Properties["Driver Status"], "Connected")
  T.truthy("rediscovered", Fixtures.bindingId("Decoder 1 IR"))
end

T.section("A controller that hangs up when asked to leave guest mode")
do
  -- It leaves guest mode, and closes the connection that asked.
  h.emu.exitInGuest = "close"
  h.emu.exitAtPrompt = "close"
  h.emu.console.guest = { kind = "DEC", id = 1 }
  h.emu.decoders[1].routes.video = 1
  local before = exitsSent(h.net)
  local output = logged(function()
    reconnect()
    Local.advance(70 * 1000)
  end)
  T.contains("is reported", output, "of the controller being asked to leave guest mode")
  T.eq("the driver reconnects", Properties["Driver Status"], "Connected")
  T.eq("and works", Variables["Decoder 1 Source"], "1")
  T.eq("having asked once", exitsSent(h.net) - before, 1)
  -- Guest mode again. The controller has answered commands since.
  h.emu.console.guest = { kind = "DEC", id = 1 }
  h.emu.decoders[1].routes.video = 2
  Local.advance(3 * 60 * 1000)
  T.eq("once it has answered commands again, it is asked again", exitsSent(h.net) - before, 2)
  T.falsy("and leaves guest mode", h.emu.console.guest)
  T.eq("connected", Properties["Driver Status"], "Connected")
  T.eq("and working", Variables["Decoder 1 Source"], "2")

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

  -- A different address is a different controller, which has refused nothing.
  h.emu.exitInGuest = "success"
  Properties["IP Address"] = "192.168.6.150"
  OnPropertyChanged("IP Address")
  Local.advance(70 * 1000)
  T.eq("a controller at a new address is asked", exitsSent(h.net) - before, 2)
  T.falsy("and leaves guest mode", h.emu.console.guest)
  T.eq("connected", Properties["Driver Status"], "Connected")
  h.emu.exitAtPrompt = "success"
end

T.finish()
