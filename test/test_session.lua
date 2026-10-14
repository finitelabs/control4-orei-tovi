-- Pins the command session's framing against the ways a prompt-delimited CLI can
-- desynchronize: a prompt split across reads, CRLF split across reads, a connect
-- banner with its own prompt, an echoing server, a reply that times out and then
-- arrives late, the RESET confirmation question, and queue priority/coalescing.
-- Pins synchronizing in particular: the session writes nothing until the
-- controller's greeting has arrived, then a bare CR, and is ready on the prompt
-- that answers it, or failing that on the status block that answers TOV GET
-- STATUS. EXITGUEST goes only to a controller that drew nothing in two rounds of
-- both and one more CR, once, and not again after a connection that closed on it
-- until a command has been answered or ten minutes have passed. Apart from that,
-- nothing a connection learned carries over to the next.
-- Also pins the Telnet filter that sits underneath it.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_session.lua)

local T = require("testlib")
local Local = require("c4_local")
local Fixtures = require("tovi_fixtures")
local Session = require("tovi.session")
local TelnetFilter = require("tovi.telnet")
local log = require("lib.logging")

local sessions = 0

--- A session wired to a list of written commands. Each gets its own name, because
--- a session's timers are keyed by it.
local function newSession(opts)
  opts = opts or {}
  sessions = sessions + 1
  local h = { writes = {}, ready = 0, answered = 0, lost = {} }
  h.session = Session:new({
    name = opts.name or ("Test" .. sessions),
    write = function(data)
      h.writes[#h.writes + 1] = data
    end,
    onReady = function()
      h.ready = h.ready + 1
    end,
    onAnswered = function()
      h.answered = h.answered + 1
    end,
    onLost = function(reason)
      h.lost[#h.lost + 1] = reason
    end,
  })
  return h
end

local BANNER = "\r\nWelcome to X4UH-CB\r\nX4UH-CB> "
local EXITED = "[SUCCESS]Exit guest.\r\nX4UH-CB> "
local STATUS = table.concat({
  "================================",
  "              X4UH-CB Status Info",
  "",
  "ENC     Type            EDID    IP               NET/Sig",
  "001     X4UH-UC-ETX     DF000   169.254.010.001  On /On",
  "",
  "DEC     Type            From    IP               NET/HDMI  Res  Mode",
  "001     X4UH-KVM-ERX    001     169.254.020.001  On /On    00   MX",
  "================================",
  "X4UH-CB> ",
}, "\r\n")
local NOT_ANSWERING = "The controller is not answering commands"

--- Answers a sync as a controller at a normal prompt does: a prompt for the CR.
local function answerSync(h)
  h.session:feed("X4UH-CB> ")
  Local.advance(400)
end

--- Opens a session and completes the sync.
local function openReady(h)
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  answerSync(h)
end

--- How long an unanswered CR is waited for, then an unanswered status request,
--- and the two together: one round.
local CR_WAIT, STATUS_WAIT = 5300, 20000
local ROUND = CR_WAIT + STATUS_WAIT

--- Opens a session on a controller that answers nothing, up to EXITGUEST: two
--- rounds of CR and status request, and one more CR.
local function openSilent(h)
  h.session:open()
  Local.advance(300)
  Local.advance(ROUND)
  Local.advance(ROUND)
  Local.advance(CR_WAIT)
end

--- Runs fn with logging on and returns what it printed.
local function logged(fn)
  log:setLogMode("Print")
  local _, _, output = T.capture(fn)
  log:setLogMode("")
  return output
end

--- Captures a request's outcome.
local function capture(d)
  local result = {}
  d:next(function(lines)
    result.lines = lines
  end, function(err)
    result.err = err
  end)
  return result
end

--- How many of a session's writes carried EXITGUEST.
local function exits(h)
  local count = 0
  for _, data in ipairs(h.writes) do
    if data:find("EXITGUEST", 1, true) then
      count = count + 1
    end
  end
  return count
end

T.section("Sync before the first command")
do
  local h = newSession()
  h.session:open()
  local r = capture(h.session:request("TOV GET STATUS"))
  T.eq("nothing is written on connect", h.writes, {})
  h.session:feed("\r\nWelcome to X4UH-CB\r\n")
  Local.advance(200)
  h.session:feed("X4UH-CB> ")
  Local.advance(299)
  T.eq("nor while the greeting is still arriving", h.writes, {})
  Local.advance(1)
  T.eq("then a bare CR, as a person pressing Enter", h.writes, { "\r" })
  Local.advance(2000)
  T.eq("the greeting's prompt does not make it ready", { h.ready, #h.writes }, { 0, 1 })
  h.session:feed("X4UH-CB> ")
  T.eq("holds commands until the line has gone quiet", #h.writes, 1)
  Local.advance(2300)
  T.eq("ready once", h.ready, 1)
  T.eq("command sent after the sync", h.writes[2], "TOV GET STATUS\r")
  h.session:feed("[SUCCESS]ok\r\nX4UH-CB> ")
  T.eq("reply not confused by the sync's prompts", r.lines, { "[SUCCESS]ok" })
  T.eq("and a working controller is never sent EXITGUEST", exits(h), 0)
end

T.section("A greeting that keeps arriving")
do
  local h = newSession()
  h.session:open()
  for _ = 1, 9 do
    h.session:feed("noise\r\n")
    Local.advance(200)
  end
  h.session:feed("noise\r\n")
  Local.advance(199)
  T.eq("holds the session up for two seconds", h.writes, {})
  Local.advance(1)
  T.eq("and no longer", h.writes, { "\r" })
end

T.section("No greeting at all")
do
  -- The controller's rear RS-232 port, or firmware that waits to be spoken to.
  local h = newSession()
  h.session:open()
  Local.advance(300)
  T.eq("the CR goes out anyway", h.writes, { "\r" })
  answerSync(h)
  T.eq("and its prompt is enough", h.ready, 1)
end

T.section("A banner that arrives after the CR")
do
  local h = newSession()
  h.session:open()
  Local.advance(300)
  h.session:feed(BANNER)
  Local.advance(2000)
  T.eq("is not taken for the CR's answer", h.ready, 0)
  h.session:feed("X4UH-CB> ")
  Local.advance(2300)
  T.eq("the prompt behind it is", h.ready, 1)

  -- Both in one read: on one line (a prompt has no newline after it), or with
  -- the CR LF a command line usually prints before its prompt.
  for name, both in pairs({
    ["one line"] = BANNER .. "X4UH-CB> ",
    ["two lines"] = BANNER .. "\r\nX4UH-CB> ",
  }) do
    h = newSession()
    h.session:open()
    Local.advance(300)
    local output = logged(function()
      h.session:feed(both)
      Local.advance(400)
    end)
    T.eq(name .. ": the second prompt answers the CR", { h.ready, h.writes }, { 1, { "\r" } })
    T.excludes(name .. ": and nothing is said about carriage returns", output, "carriage return")
  end
end

T.section("An echoing server")
do
  local h = newSession()
  h.session:open()
  Local.advance(300)
  h.session:feed("\r\nX4UH-CB> ")
  Local.advance(400)
  T.eq("an echoed CR in front of the prompt is still nothing", h.ready, 1)
end

T.section("The line must go quiet after the prompt")
do
  local h = newSession()
  h.session:open()
  Local.advance(300)
  h.session:feed("X4UH-CB> ")
  Local.advance(200)
  h.session:feed("X4UH-CB> ")
  Local.advance(200)
  T.eq("not ready while prompts are still arriving", h.ready, 0)
  Local.advance(200)
  T.eq("then ready", h.ready, 1)
end

T.section("A slow controller's answers are not taken for each other")
do
  local h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  local r = capture(h.session:request("TOV GET STATUS"))
  Local.advance(300)
  Local.advance(900)
  h.session:feed("X4UH-CB> ")
  Local.advance(1100)
  T.eq("the line must stay quiet as long as the answer took", { h.ready, #h.writes }, { 0, 1 })
  Local.advance(100)
  T.eq("then ready", h.ready, 1)
  h.session:feed("status\r\nX4UH-CB> ")
  T.eq("and the command gets its own reply", r.lines, { "status" })
end

T.section("A prompt late in the wait still counts")
do
  local h = newSession()
  h.session:open()
  Local.advance(300)
  Local.advance(4900)
  h.session:feed("X4UH-CB> ")
  Local.advance(5200)
  T.eq("ready", h.ready, 1)
  T.eq("without starting over", h.writes, { "\r" })
end

T.section("A reply still arriving keeps the line busy")
do
  local h = newSession()
  h.session:open()
  local r = capture(h.session:request("TOV GET STATUS"))
  Local.advance(300)
  h.session:feed("X4UH-CB> ")
  Local.advance(200)
  h.session:feed("====\r\nlate status")
  Local.advance(200)
  T.eq("not ready on data that has not reached its prompt", { h.ready, #h.writes }, { 0, 1 })
  h.session:feed("\r\n====\r\nX4UH-CB> ")
  Local.advance(400)
  T.eq("the command goes out after it", h.writes[2], "TOV GET STATUS\r")
  h.session:feed("[SUCCESS]ok\r\nX4UH-CB> ")
  T.eq("and gets its own reply", r.lines, { "[SUCCESS]ok" })
end

T.section("A status block in the greeting")
do
  -- A poll that was in flight when the connection was made, on the serial port.
  local h = newSession()
  h.session:open()
  h.session:feed(STATUS)
  Local.advance(300)
  T.eq("is part of the greeting: the CR still goes out", h.writes, { "\r" })
  Local.advance(5000)
  T.eq("and nothing is ready on it", h.ready, 0)
end

T.section("A greeting with no prompt")
do
  local h = newSession()
  h.session:open()
  h.session:feed("\r\nWelcome to X4UH-CB\r\n")
  Local.advance(300)
  h.session:feed("X4UH-CB> ")
  Local.advance(400)
  T.eq("is not left in front of the CR's prompt", { h.ready, h.writes }, { 1, { "\r" } })
end

T.section("A line that never goes quiet after the answer")
do
  -- Another client on the shared command line. An answer shows a working
  -- controller; the quiet only guards against replies that were still owed.
  local h = newSession()
  h.session:open()
  Local.advance(300)
  h.session:feed("X4UH-CB> ")
  local output = logged(function()
    for _ = 1, 26 do
      Local.advance(200)
      h.session:feed("noise\r\n")
    end
    Local.advance(99)
    T.eq("is given 5 s beyond the quiet period", h.ready, 0)
    Local.advance(1)
  end)
  T.eq("and then the session is ready all the same", { h.ready, h.writes }, { 1, { "\r" } })
  T.contains("saying why it waited", output, "its command line has not gone quiet")

  -- The same on the status request, where the quiet period is 5 s.
  h = newSession()
  h.session:open()
  Local.advance(300)
  Local.advance(CR_WAIT)
  h.session:feed(STATUS)
  for _ = 1, 2 do
    Local.advance(4000)
    h.session:feed(STATUS)
  end
  Local.advance(1999)
  T.eq("on the status request it is given 10 s", h.ready, 0)
  Local.advance(1)
  T.eq("then ready", h.ready, 1)
  T.eq("and a controller that answered is never sent EXITGUEST", exits(h), 0)
end

T.section("A controller that answers commands but not a bare CR")
do
  -- Not seen on an X4UH-CB either way, so it must still connect.
  local h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  Local.advance(CR_WAIT - 1)
  T.eq("waits for the CR's prompt", h.writes, { "\r" })
  Local.advance(1)
  T.eq("then asks for the status, which a real controller answers", h.writes[2], "TOV GET STATUS\r")
  T.eq("not ready on the asking", h.ready, 0)
  local output = logged(function()
    h.session:feed(STATUS)
    Local.advance(4999)
    T.eq("one status block looks like another, so the line must stay quiet for 5 s", h.ready, 0)
    Local.advance(1)
  end)
  T.eq("the status block shows a working command line", h.ready, 1)
  T.contains("and the log says how it connected", output, "did not answer a carriage return in time")
  T.eq("without EXITGUEST", exits(h), 0)
  -- The same after a timeout: the CR is asked every time, for one missed
  -- answer does not show a controller that never gives one.
  h.session:request("TOV SET DEC 001 OUTPUT OFF", { timeoutMs = 1000 })
  local second = capture(h.session:request("TOV SET DEC 001 OUTPUT ON"))
  Local.advance(1100)
  T.eq("the resync starts with the bare CR again", h.writes[#h.writes], "\r")
  Local.advance(CR_WAIT)
  T.eq("and asks for the status when it goes unanswered", h.writes[#h.writes], "TOV GET STATUS\r")
  -- The reply that timed out turns up now. It is not the status.
  h.session:feed("[SUCCESS]Set decoder 001 output off.\r\nX4UH-CB> ")
  Local.advance(6000)
  T.eq("a reply that was still owed is not taken for it", h.writes[#h.writes], "TOV GET STATUS\r")
  h.session:feed(STATUS)
  Local.advance(11200)
  T.eq("the status block is, and the next command goes out", h.writes[#h.writes], "TOV SET DEC 001 OUTPUT ON\r")
  T.eq("still without EXITGUEST", exits(h), 0)
  h.session:feed("[SUCCESS]ok\r\nX4UH-CB> ")
  T.eq("and is answered", second.lines, { "[SUCCESS]ok" })
end

T.section("A CR that is answered late")
do
  local h = newSession()
  h.session:open()
  Local.advance(300)
  Local.advance(CR_WAIT)
  h.session:feed("X4UH-CB> ")
  Local.advance(6000)
  T.eq("its prompt is not the status reply", h.ready, 0)
  h.session:feed(STATUS)
  Local.advance(20 * 1000)
  T.eq("which still makes it ready", h.ready, 1)
  T.eq("without EXITGUEST", exits(h), 0)
end

T.section("A status reply that takes as long as a status poll may")
do
  local h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  Local.advance(CR_WAIT)
  Local.advance(15000)
  T.eq("is waited for", { h.ready, h.writes }, { 0, { "\r", "TOV GET STATUS\r" } })
  h.session:feed(STATUS)
  Local.advance(60 * 1000)
  T.eq("and makes the session ready", h.ready, 1)
  T.eq("with EXITGUEST never sent", exits(h), 0)
end

T.section("A controller that answers, but not as expected")
do
  -- An earlier build took any prompt after its CR. Nothing it could connect to
  -- may be refused, so prompts that are not the two answers still count in the end.
  local h = newSession()
  h.session:open()
  Local.advance(300)
  h.session:feed("unexpected\r\nX4UH-CB> ")
  Local.advance(CR_WAIT)
  Local.advance(STATUS_WAIT - 1)
  T.eq("the session asks for both answers first", { h.ready, h.writes }, { 0, { "\r", "TOV GET STATUS\r" } })
  local output = logged(function()
    Local.advance(1)
  end)
  T.eq("then goes on with what it did hear", h.ready, 1)
  T.contains("and says so", output, "answered neither a carriage return nor TOV GET STATUS as expected")
  T.eq("without EXITGUEST", exits(h), 0)
end

T.section("Output that shows a command line without reaching a prompt")
do
  -- The status block with another client's typing after its prompt.
  local h = newSession()
  h.session:open()
  Local.advance(300)
  Local.advance(CR_WAIT)
  h.session:feed(STATUS .. "\r\nTOV GET ")
  Local.advance(STATUS_WAIT)
  T.eq("is not silence", { h.ready, exits(h) }, { 1, 0 })

  h = newSession()
  h.session:open()
  Local.advance(300)
  h.session:feed("X4UH-CB> TOV GET ")
  Local.advance(ROUND)
  T.eq("nor when it follows the CR", { h.ready, exits(h) }, { 1, 0 })
end

T.section("Output that never reaches a prompt and shows no command line")
do
  -- Guest mode is a pipe: what the endpoint's serial device answers comes back.
  local h = newSession()
  h.session:open()
  Local.advance(300)
  for _ = 1, 2 do
    h.session:feed("ERR 12>\r\n?")
    Local.advance(CR_WAIT)
    h.session:feed("ERR 12>\r\n?")
    Local.advance(STATUS_WAIT - 1)
    T.eq("is silence, not a command line", h.ready, 0)
    Local.advance(1)
  end
  h.session:feed("ERR 12>\r\n?")
  Local.advance(CR_WAIT)
  T.eq("so two rounds of it and a CR lead to EXITGUEST", { h.ready, h.writes[#h.writes] }, { 0, "EXITGUEST\r" })
end

T.section("A controller that is slow to wake")
do
  -- Its command line ignores what arrives in its first half minute.
  local h = newSession()
  h.session:open()
  Local.advance(300)
  Local.advance(ROUND)
  T.eq("a round that drew nothing is followed by another, not by EXITGUEST", h.writes, {
    "\r",
    "TOV GET STATUS\r",
    "\r",
  })
  answerSync(h)
  T.eq("which a controller that was only slow answers", { h.ready, exits(h) }, { 1, 0 })

  -- Or its first minute: the last thing asked before EXITGUEST is a CR, 5 s before.
  h = newSession()
  h.session:open()
  Local.advance(300)
  Local.advance(ROUND)
  Local.advance(ROUND)
  T.eq("two rounds that drew nothing are followed by one more CR", { h.writes[5], #h.writes }, { "\r", 5 })
  Local.advance(CR_WAIT - 1)
  h.session:feed("X4UH-CB> ")
  Local.advance(2 * CR_WAIT)
  T.eq("which a controller that has just woken answers", { h.ready, exits(h) }, { 1, 0 })

  -- Output that is not the CR's answer shows a command line all the same.
  h = newSession()
  h.session:open()
  Local.advance(300)
  Local.advance(ROUND)
  Local.advance(ROUND)
  h.session:feed("[ERROR]Command not found.\r\nX4UH-CB> ")
  Local.advance(CR_WAIT)
  T.eq("and so does any other output a command line prints", { h.writes[#h.writes], exits(h) }, {
    "TOV GET STATUS\r",
    0,
  })
end

T.section("A controller that answers nothing is sent EXITGUEST")
do
  local h = newSession()
  h.session:open()
  -- A controller in guest mode still greets a new connection.
  h.session:feed(BANNER)
  Local.advance(300)
  Local.advance(ROUND)
  Local.advance(ROUND)
  Local.advance(CR_WAIT - 1)
  T.eq("not before two rounds of CR and status request, and one more CR, have drawn nothing", h.writes, {
    "\r",
    "TOV GET STATUS\r",
    "\r",
    "TOV GET STATUS\r",
    "\r",
  })
  T.eq("and its greeting did not make it ready", h.ready, 0)
  Local.advance(1)
  T.eq("then once, as the API reference gives it", h.writes[6], "EXITGUEST\r")
  -- A prompt alone proves nothing here.
  h.session:feed("X4UH-CB> ")
  Local.advance(4000)
  T.eq("its verdict is waited for", { h.ready, #h.writes }, { 0, 6 })
  local output = logged(function()
    h.session:feed(EXITED)
    T.eq("and is followed by the bare CR again", h.writes[7], "\r")
    h.session:feed("X4UH-CB> ")
    Local.advance(20 * 1000)
  end)
  T.eq("ready", h.ready, 1)
  T.contains("and the log says what it took", output, "was not answering until it was sent EXITGUEST")
  T.eq("having asked once", exits(h), 1)
end

T.section("Any verdict on EXITGUEST shows a working command line")
do
  local h = newSession()
  openSilent(h)
  h.session:feed("[ERROR]Command not found.\r\nX4UH-CB> ")
  h.session:feed("X4UH-CB> ")
  Local.advance(20 * 1000)
  T.eq("ready", h.ready, 1)
end

T.section("EXITGUEST that is taken without a word")
do
  local h = newSession()
  openSilent(h)
  Local.advance(4999)
  T.eq("the verdict is waited for", #h.writes, 6)
  Local.advance(1)
  T.eq("then the bare CR is tried again", h.writes[7], "\r")
  local output = logged(function()
    h.session:feed("X4UH-CB> ")
    Local.advance(400)
  end)
  T.eq("and its prompt is enough", h.ready, 1)
  T.contains("the log says it was not acknowledged", output, "which it did not acknowledge")
  h.session:request("TOV GET STATUS", { timeoutMs = 1000 })
  Local.advance(1100)
  T.eq("a later resync starts with the bare CR again", { h.writes[#h.writes], exits(h) }, { "\r", 1 })
  Local.advance(CR_WAIT)
  T.eq("and goes on to the status request, not to EXITGUEST", { h.writes[#h.writes], exits(h) }, {
    "TOV GET STATUS\r",
    1,
  })
end

T.section("A prompt alone after EXITGUEST")
do
  local h = newSession()
  openSilent(h)
  h.session:feed("X4UH-CB> ")
  Local.advance(60 * 1000)
  T.eq("does not pass for an answer to anything", { h.ready, h.lost }, { 0, { NOT_ANSWERING } })
  T.eq("and EXITGUEST is not repeated in the same attempt", exits(h), 1)
end

T.section("EXITGUEST is not sent twice")
do
  -- A real controller hangs up on EXITGUEST at a normal prompt, which is where
  -- a second one would land once the first has worked.
  -- A controller that leaves guest mode but prints no prompt for a bare CR.
  local h = newSession()
  openSilent(h)
  h.session:feed(EXITED)
  Local.advance(CR_WAIT)
  T.eq("an unanswered CR after the verdict leads to the status request", h.writes[#h.writes], "TOV GET STATUS\r")
  h.session:feed(STATUS)
  Local.advance(5100)
  T.eq("whose reply makes it ready", h.ready, 1)
  T.eq("having asked once", exits(h), 1)

  -- A controller that takes three seconds over every answer.
  h = newSession()
  openSilent(h)
  Local.advance(3000)
  T.eq("nothing more is written while the verdict is on its way", #h.writes, 6)
  h.session:feed(EXITED)
  h.session:feed("X4UH-CB> ")
  Local.advance(3000)
  h.session:feed("X4UH-CB> ")
  Local.advance(3200)
  T.eq("the line must stay quiet as long as the verdict took", h.ready, 0)
  Local.advance(200)
  T.eq("then ready", h.ready, 1)
  T.eq("having asked once", exits(h), 1)

  -- A verdict, and then nothing at all.
  h = newSession()
  openSilent(h)
  h.session:feed(EXITED)
  Local.advance(60 * 1000)
  T.eq("a controller that answered it is not asked again", exits(h), 1)
  T.eq("nor given up on", { h.ready, h.lost }, { 1, {} })
end

T.section("A verdict on EXITGUEST that arrives after the session stopped waiting for it")
do
  local h = newSession()
  openSilent(h)
  local r = capture(h.session:request("TOV GET STATUS"))
  Local.advance(5000)
  T.eq("the bare CR is out", h.writes[7], "\r")
  Local.advance(1000)
  h.session:feed(EXITED)
  h.session:feed("X4UH-CB> ")
  Local.advance(6200)
  T.eq("the line must stay quiet as long as the verdict took", { h.ready, #h.writes }, { 0, 7 })
  Local.advance(200)
  T.eq("then ready, without starting over", { h.ready, h.writes[8] }, { 1, "TOV GET STATUS\r" })
  h.session:feed(STATUS)
  T.eq("and the command gets its own reply", r.lines ~= nil, true)
  T.eq("having asked once", exits(h), 1)

  -- The late verdict and the CR's prompt in one read.
  h = newSession()
  openSilent(h)
  Local.advance(5000)
  Local.advance(1000)
  h.session:feed("[SUCCESS]Exit guest.\r\nX4UH-CB> \r\nX4UH-CB> ")
  Local.advance(6400)
  T.eq("the prompt behind a late verdict answers the CR", { h.ready, #h.writes }, { 1, 7 })
end

T.section("A connection that closes just after EXITGUEST")
do
  -- What a real X4UH-CB did to a driver that opened with EXITGUEST.
  local h = newSession()
  openSilent(h)
  T.eq("EXITGUEST is out", h.writes[#h.writes], "EXITGUEST\r")
  Local.advance(4999)
  local output, blamed
  output = logged(function()
    blamed = h.session:transportLost()
    h.session:close("Connection closed by the controller")
  end)
  T.contains("is blamed on it", output, "closed within 5 s of the controller being asked to leave guest mode")
  T.eq("and the caller is told", blamed, true)
  h.session:open()
  Local.advance(300 + 3 * ROUND - 1)
  T.eq("the next connection gets three rounds of CR and status request", h.lost, {})
  Local.advance(1)
  T.eq("before it is reported", h.lost, { NOT_ANSWERING })
  T.eq("and no EXITGUEST", exits(h), 1)
  -- Until the controller has answered a command.
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  answerSync(h)
  T.eq("a controller that answers still connects", h.ready, 1)
  h.session:close("Connection closed by the controller")
  openSilent(h)
  T.eq("a prompt is not an answered command", exits(h), 1)
  h.session:close("Connection closed by the controller")
  openReady(h)
  h.session:request("TOV GET STATUS")
  h.session:feed(STATUS)
  h.session:close("Connection closed by the controller")
  openSilent(h)
  T.eq("once one has been answered, EXITGUEST may be tried again", exits(h), 2)

  -- Or ten minutes have passed: a command line that executes nothing has nothing to lose.
  Local.advance(1000)
  h.session:transportLost()
  h.session:close("Connection closed by the controller")
  openSilent(h)
  T.eq("ruled out again by another hang-up", exits(h), 2)
  h.session:close("Connection closed by the controller")
  Local.advance(10 * 60 * 1000)
  openSilent(h)
  T.eq("it is tried again after ten minutes", exits(h), 3)

  -- Or the session is about to be attached to a different controller.
  Local.advance(1000)
  h.session:transportLost()
  h.session:close("Connection closed by the controller")
  h.session:forgetRefusal()
  openSilent(h)
  T.eq("or once the refusal is forgotten", exits(h), 4)
end

T.section("A connection that closes just after EXITGUEST was answered")
do
  -- What a controller prints before it hangs up is not known.
  local h = newSession()
  openSilent(h)
  h.session:feed(EXITED)
  Local.advance(1000)
  local output = logged(function()
    h.session:transportLost()
    h.session:close("Connection closed by the controller")
  end)
  T.contains(
    "is blamed on it all the same",
    output,
    "closed within 5 s of the controller being asked to leave guest mode"
  )
  openSilent(h)
  T.eq("and the next connection is not sent EXITGUEST", exits(h), 1)

  -- Answered, ready, and then hung up on.
  h = newSession()
  openSilent(h)
  h.session:feed(EXITED)
  h.session:feed("X4UH-CB> ")
  Local.advance(400)
  T.eq("ready", h.ready, 1)
  Local.advance(1000)
  output = logged(function()
    h.session:transportLost()
    h.session:close("Connection closed by the controller")
  end)
  T.contains("even once the session was ready", output, "being asked to leave guest mode")
  openSilent(h)
  T.eq("and the next connection is not sent EXITGUEST", exits(h), 1)
end

T.section("A connection that closes later is not blamed on EXITGUEST")
do
  -- Still synchronizing, five seconds after.
  local h = newSession()
  openSilent(h)
  Local.advance(5000)
  local output, blamed
  output = logged(function()
    blamed = h.session:transportLost()
    h.session:close("Connection closed by the controller")
  end)
  T.excludes("while still synchronizing", output, "leave guest mode")
  T.eq("and the caller is told so", blamed, false)
  openSilent(h)
  T.eq("so EXITGUEST is tried again", exits(h), 2)
  -- Connected through EXITGUEST, and dropped a minute on.
  h.session:feed(EXITED)
  h.session:feed("X4UH-CB> ")
  Local.advance(400)
  T.eq("ready", h.ready, 1)
  Local.advance(60 * 1000)
  output = logged(function()
    h.session:transportLost()
    h.session:close("Connection closed by the controller")
  end)
  T.eq("a working connection that drops is the transport's to report", output, "")
  openSilent(h)
  T.eq("and EXITGUEST is tried again", exits(h), 3)
  -- Closed by the driver itself, a second after EXITGUEST.
  Local.advance(1000)
  h.session:close("Reconnecting")
  openSilent(h)
  T.eq("a close of the driver's own is not the controller hanging up", exits(h), 4)
end

T.section("Nothing carries over from one connection to the next")
do
  -- A connection that ended with EXITGUEST unanswered.
  local h = newSession()
  h.session:open()
  Local.advance(90 * 1000)
  T.eq("the first connection gave up", { h.lost, exits(h) }, { { NOT_ANSWERING }, 1 })
  local written = #h.writes
  h.session:open()
  -- A greeting in two reads.
  h.session:feed(BANNER)
  Local.advance(120)
  h.session:feed("\r\n")
  Local.advance(299)
  T.eq("the next is not ready on its greeting", { h.ready, #h.writes - written }, { 0, 0 })
  Local.advance(1)
  T.eq("it starts with the bare CR", { #h.writes - written, h.writes[#h.writes] }, { 1, "\r" })
  Local.advance(CR_WAIT)
  T.eq("then the status request", h.writes[#h.writes], "TOV GET STATUS\r")
  Local.advance(STATUS_WAIT + ROUND + CR_WAIT - 1)
  T.eq("and only after two rounds and a CR, EXITGUEST", exits(h), 1)
  Local.advance(1)
  T.eq("again", exits(h), 2)
  h.session:close("Reconnecting")

  -- A connection that closes during its greeting has been asked nothing.
  h.session:open()
  h.session:feed("X4UH-CB> ")
  Local.advance(100)
  local output = logged(function()
    h.session:transportLost()
    h.session:close("Connection closed by the controller")
  end)
  T.excludes("a close during the greeting is not blamed on EXITGUEST", output, "leave guest mode")
  openSilent(h)
  T.eq("which is still tried afterwards", exits(h), 3)
end

T.section("A connection that closes before the session is ready")
do
  local h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(400)
  local output = logged(function()
    h.session:transportLost()
  end)
  T.contains("is reported with how long it lasted", output, "closed 0.4 s after the controller accepted it")
  T.contains("and what the controller had sent", output, "having sent 'Welcome to X4UH-CB X4UH-CB>'")
  T.excludes("without blaming EXITGUEST", output, "leave guest mode")
  h.session:close("Connection closed by the controller")

  h.session:open()
  output = logged(function()
    h.session:transportLost()
  end)
  T.contains("or that it had sent nothing", output, "having sent nothing")
  h.session:close("Connection closed by the controller")
  output = logged(function()
    h.session:transportLost()
  end)
  T.eq("a transport that never came up has nothing to report", output, "")

  openReady(h)
  output = logged(function()
    h.session:transportLost()
  end)
  T.eq("a working connection that drops is the transport's to report", output, "")
end

T.section("A session that gives up says what it heard")
do
  -- Output that never reaches a prompt is the likeliest reason to give up.
  local h = newSession()
  h.session:open()
  h.session:feed("\r\nlogin: ")
  local output = logged(function()
    Local.advance(90 * 1000)
  end)
  T.eq("not answering", h.lost, { NOT_ANSWERING })
  T.contains("with how long it waited", output, "answered nothing in the 8")
  T.contains("in words that fit a serial port too", output, "s since the connection opened")
  T.contains("and what the controller had sent", output, "having sent 'login:'")

  -- A session that worked, and then gives up after a timeout.
  h = newSession()
  openReady(h)
  h.session:request("TOV GET STATUS", { timeoutMs = 1000 })
  output = logged(function()
    Local.advance(2 * 60 * 1000)
  end)
  T.eq("one that had worked gives up too", h.lost, { NOT_ANSWERING })
  T.excludes("without saying it has answered nothing since it connected", output, "answered nothing in the")
end

T.section("Everything received while synchronizing is in the Ultra log")
do
  local h = newSession()
  h.session:open()
  Local.advance(300)
  local level = log:getLogLevel()
  log:setLogLevel("6 - Ultra")
  local output = logged(function()
    h.session:feed("no prompt here\r\n")
  end)
  log:setLogLevel(level)
  T.contains("prompt or not", output, "sync <~ no prompt here<CR><LF>")
end

T.section("The first answered command is reported")
do
  local h = newSession()
  openReady(h)
  T.eq("a prompt is not an answer", h.answered, 0)
  h.session:request("TOV GET STATUS")
  h.session:feed("status\r\nX4UH-CB> ")
  h.session:request("TOV GET STATUS")
  h.session:feed("status\r\nX4UH-CB> ")
  T.eq("once", h.answered, 1)
  h.session:close("Reconnecting")
  openReady(h)
  h.session:request("TOV GET DEC 999 STATUS")
  h.session:feed("[ERROR]Decoder 999 does not exist.\r\nX4UH-CB> ")
  T.eq("and again on the next connection, an error being an answer too", h.answered, 2)
end

T.section("Split prompt and split CRLF")
do
  local h = newSession()
  openReady(h)
  local r = capture(h.session:request("TOV SET DEC 001 SWITCH 002 VIDEO"))
  h.session:feed("[SUCCESS]Set decoder 001 video from encoder 002.\r")
  h.session:feed("\nX4UH")
  T.eq("incomplete prompt waits", r.lines, nil)
  h.session:feed("-CB> ")
  T.eq("completes on the prompt", r.lines, { "[SUCCESS]Set decoder 001 video from encoder 002." })
end

T.section("Echoed command lines are dropped")
do
  local h = newSession()
  openReady(h)
  local r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed("TOV GET GPIO 1 LEVEL\r\n[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\nX4UH-CB> ")
  T.eq("echo removed", r.lines, { "[SUCCESS]Get GPIO 01 real input level 1.", "" })
end

T.section("[ERROR] rejects")
do
  local h = newSession()
  openReady(h)
  local r = capture(h.session:request("TOV GET DEC 999 STATUS"))
  h.session:feed("[ERROR]Decoder 999 does not exist.\r\nX4UH-CB> ")
  T.eq("error text", r.err, "Decoder 999 does not exist.")
end

T.section("Timeout, late reply, resync")
do
  local h = newSession()
  openReady(h)
  local first = capture(h.session:request("TOV GET STATUS", { timeoutMs = 1000 }))
  local second = capture(h.session:request("TOV SET DEC 001 OUTPUT ON"))
  Local.advance(1100)
  T.eq("first timed out", first.err, "Timed out waiting for the controller")
  T.eq("resync sent, not the next command", h.writes[#h.writes], "\r")
  -- The late status reply arrives. Its prompt is not the answer to the resync.
  h.session:feed("====\r\nlate status\r\n====\r\nX4UH-CB> ")
  Local.advance(2000)
  T.eq("the late reply does not end the resync", h.writes[#h.writes], "\r")
  answerSync(h)
  Local.advance(2000)
  T.eq("next command sent after resync", h.writes[#h.writes], "TOV SET DEC 001 OUTPUT ON\r")
  h.session:feed("[SUCCESS]Set decoder 001 output on.\r\nX4UH-CB> ")
  T.eq("gets its own reply", second.lines, { "[SUCCESS]Set decoder 001 output on." })
end

T.section("A late reply and the resync's prompt in one read")
do
  -- A controller that was busy writes both back to back, with the CR LF a
  -- command line prints before its prompt.
  local h = newSession()
  openReady(h)
  h.session:request("TOV SET DEC 001 OUTPUT OFF", { timeoutMs = 1000 })
  local second = capture(h.session:request("TOV SET DEC 001 OUTPUT ON"))
  Local.advance(1100)
  local writes = #h.writes
  h.session:feed("[SUCCESS]Set decoder 001 output off.\r\nX4UH-CB> \r\nX4UH-CB> ")
  Local.advance(400)
  T.eq("the second prompt ends the resync", { #h.writes - writes, h.writes[#h.writes] }, {
    1,
    "TOV SET DEC 001 OUTPUT ON\r",
  })
  h.session:feed("[SUCCESS]Set decoder 001 output on.\r\nX4UH-CB> ")
  T.eq("and the next command gets its own reply", second.lines, { "[SUCCESS]Set decoder 001 output on." })
end

T.section("Three timeouts give up")
do
  local h = newSession()
  openReady(h)
  for _ = 1, 3 do
    h.session:request("TOV GET STATUS", { timeoutMs = 1000 })
  end
  local pending = capture(h.session:request("TOV SET DEC 001 OUTPUT ON"))
  for _ = 1, 3 do
    Local.advance(1100)
    answerSync(h)
  end
  T.eq("lost once", h.lost, { "Controller stopped responding" })
  T.eq("pending command failed", pending.err, "Controller stopped responding")
  T.falsy("closed", h.session:isOpen())
  local after = capture(h.session:request("TOV GET STATUS"))
  T.eq("refuses new work while closed", after.err, "Not connected to the controller")
end

T.section("A controller that never prints anything")
do
  local h = newSession()
  h.session:open()
  Local.advance(86 * 1000)
  T.eq("never ready", h.ready, 0)
  T.eq("not lost before the third attempt has run out", h.lost, {})
  T.eq("which went on from its CR to EXITGUEST", { exits(h), h.writes[5], h.writes[6] }, { 1, "\r", "EXITGUEST\r" })
  T.eq("and then to the CR and the status request again", { h.writes[7], h.writes[8] }, {
    "\r",
    "TOV GET STATUS\r",
  })
  local output = logged(function()
    Local.advance(600)
  end)
  T.eq("then reported as not answering", h.lost, { NOT_ANSWERING })
  T.contains("with what it had sent", output, "having sent nothing")
end

T.section("A command line that stops executing")
do
  -- Something put it in guest mode: commands time out and a CR draws nothing.
  local h = newSession()
  openReady(h)
  h.session:request("TOV GET STATUS", { timeoutMs = 1000 })
  local second = capture(h.session:request("TOV SET DEC 001 OUTPUT ON"))
  Local.advance(1100)
  T.eq("the resync starts with a bare CR", h.writes[#h.writes], "\r")
  Local.advance(CR_WAIT)
  T.eq("then asks for the status", h.writes[#h.writes], "TOV GET STATUS\r")
  Local.advance(STATUS_WAIT)
  T.eq("then both again", h.writes[#h.writes], "\r")
  Local.advance(ROUND)
  T.eq("then the CR once more", { h.writes[#h.writes], exits(h) }, { "\r", 0 })
  Local.advance(CR_WAIT)
  T.eq("and only then tries EXITGUEST", h.writes[#h.writes], "EXITGUEST\r")
  h.session:feed(EXITED)
  h.session:feed("X4UH-CB> ")
  Local.advance(500)
  T.eq("after which the waiting command goes out", h.writes[#h.writes], "TOV SET DEC 001 OUTPUT ON\r")
  h.session:feed("[SUCCESS]ok\r\nX4UH-CB> ")
  T.eq("and is answered", second.lines, { "[SUCCESS]ok" })
  T.eq("on the same connection", h.lost, {})
  -- The next time a command times out, the ladder starts from the CR again,
  -- and a late reply is not taken for a verdict on EXITGUEST.
  h.session:request("TOV SET DEC 001 OUTPUT OFF", { timeoutMs = 1000 })
  local output = logged(function()
    Local.advance(1100)
    T.eq("a later resync starts with a bare CR again", h.writes[#h.writes], "\r")
    h.session:feed("[SUCCESS]Set decoder 001 output off.\r\nX4UH-CB> ")
    h.session:feed("X4UH-CB> ")
    Local.advance(10 * 1000)
  end)
  T.excludes("and EXITGUEST is not mentioned again", output, "EXITGUEST")
  T.eq("nor sent again", exits(h), 1)
end

T.section("A failure handler that queues another command")
do
  local h = newSession()
  openReady(h)
  local retried
  h.session:request("TOV SET DEC 001 IR SEND 0000", { timeoutMs = 1000 }):next(nil, function()
    retried = capture(h.session:request("TOV SET DEC 001 IR SEND 0001"))
  end)
  Local.advance(1100)
  T.eq("the resync goes first", h.writes[#h.writes], "\r")
  answerSync(h)
  T.eq("then the queued command", h.writes[#h.writes], "TOV SET DEC 001 IR SEND 0001\r")
  h.session:feed("[SUCCESS]ok\r\nX4UH-CB> ")
  T.eq("which gets its own reply", retried.lines, { "[SUCCESS]ok" })
end

T.section("A failure handler that closes or reopens the session")
do
  local h = newSession()
  openReady(h)
  h.session:request("TOV GET STATUS", { timeoutMs = 1000 }):next(nil, function()
    h.session:close("Stopped")
  end)
  local written = #h.writes
  Local.advance(1100)
  T.eq("closing: nothing more is written", #h.writes, written)
  Local.advance(20 * 1000)
  T.eq("and nothing is reported lost", h.lost, {})

  h = newSession()
  openReady(h)
  h.session:request("TOV GET STATUS", { timeoutMs = 1000 }):next(nil, function()
    h.session:close("Reconnecting")
    h.session:open()
  end)
  written = #h.writes
  Local.advance(1100)
  Local.advance(300)
  T.eq("reopening: the new sync starts once", { #h.writes - written, h.writes[#h.writes] }, { 1, "\r" })
end

T.section("Output nobody asked for")
do
  local h = newSession()
  openReady(h)
  local function warnings(fn)
    log:setLogMode("Print")
    local ok, _, output = T.capture(fn)
    log:setLogMode("")
    local _, count = output:gsub("did not ask for", "")
    return ok and count
  end
  T.eq(
    "a stray prompt is not worth a warning",
    warnings(function()
      h.session:feed("X4UH-CB> ")
    end),
    0
  )
  T.eq(
    "output is reported once",
    warnings(function()
      h.session:feed("[ERROR]Command not found.\r\nX4UH-CB> ")
      h.session:feed("[ERROR]Command not found.\r\nX4UH-CB> ")
    end),
    1
  )
  local r = capture(h.session:request("TOV GET STATUS"))
  h.session:feed("status\r\nX4UH-CB> ")
  T.eq("and commands carry on", r.lines, { "status" })
  h.session:close("Reconnecting")
  openReady(h)
  T.eq(
    "and again after a reconnect",
    warnings(function()
      h.session:feed("[ERROR]Command not found.\r\nX4UH-CB> ")
    end),
    1
  )
end

T.section("RESET question is declined")
do
  local h = newSession()
  openReady(h)
  local r = capture(h.session:request("TOV SET RESET"))
  h.session:feed('Sure to RESET system to default settings? Type "Yes" after next prompt to confirm...\r\nX4UH-CB> ')
  T.eq("answered No", h.writes[#h.writes], "No\r")
  h.session:feed("[SUCCESS]RESET process ignored.\r\nX4UH-CB> ")
  T.eq("request completes with the cancel", r.lines, { "[SUCCESS]RESET process ignored." })

  -- Each of the three questions as the emulator words them, which is as the API
  -- reference does, with its empty line before the prompt.
  local emu = Fixtures.emulator({ banner = "prompt" })
  local session = Session:new({
    name = "Emulated",
    write = function(data)
      emu:receive(data)
    end,
  })
  table.insert(emu.listeners, function(text)
    C4:SetTimer(5, function()
      session:feed(text)
    end)
  end)
  session:open()
  Local.advance(1000)
  T.truthy("a session on the emulator is ready", session:isReady())
  for _, command in ipairs({ "TOV SET RESET", "TOV SET RESET NETWORK", "TOV SET RESET ALL" }) do
    r = capture(session:request(command))
    Local.advance(100)
    T.eq(command .. " is answered No", emu.log[#emu.log], "No")
    T.eq(command .. " completes with the cancel", r.lines, { "[SUCCESS]RESET process ignored.", "" })
  end
  T.falsy("and no question is left open", emu.console.pendingReset)
end

T.section("Priority and coalescing")
do
  local h = newSession()
  openReady(h)
  capture(h.session:request("TOV GET STATUS", { priority = Session.Priority.LOW }))
  local low = capture(h.session:request("TOV GET DEC 001 STATUS", { priority = Session.Priority.LOW }))
  local a =
    capture(h.session:request("TOV SET DEC 001 SWITCH 001 VIDEO", { priority = Session.Priority.HIGH, key = "r1" }))
  local b =
    capture(h.session:request("TOV SET DEC 001 SWITCH 003 VIDEO", { priority = Session.Priority.HIGH, key = "r1" }))
  h.session:feed("status\r\nX4UH-CB> ")
  T.eq("high priority jumps the queue", h.writes[#h.writes], "TOV SET DEC 001 SWITCH 003 VIDEO\r")
  h.session:feed("[SUCCESS]Set decoder 001 video from encoder 003.\r\nX4UH-CB> ")
  T.eq("both waiters get the newest reply", { a.lines[1], b.lines[1] }, {
    "[SUCCESS]Set decoder 001 video from encoder 003.",
    "[SUCCESS]Set decoder 001 video from encoder 003.",
  })
  T.eq("low priority waited", low.lines, nil)
  T.eq("then runs", h.writes[#h.writes], "TOV GET DEC 001 STATUS\r")
end

T.section("Close fails everything pending")
do
  local h = newSession()
  openReady(h)
  local a = capture(h.session:request("TOV GET STATUS"))
  local b = capture(h.session:request("TOV GET STATUS", { key = "x" }))
  h.session:close("Socket dropped")
  T.eq("in flight", a.err, "Socket dropped")
  T.eq("queued", b.err, "Socket dropped")
end

T.section("Telnet filter")
do
  local f = TelnetFilter:new()
  local text, replies = f:filter("\255\251\1\255\253\3Hello\255\255World")
  T.eq("text", text, "Hello\255World")
  T.eq("refuses WILL ECHO and DO SGA", replies, "\255\254\1\255\252\3")
  text, replies = f:filter("\255\251\1again")
  T.eq("refuses each option once", replies, "")
  T.eq("still strips it", text, "again")
  text = f:filter("A\255")
  T.eq("split IAC held back", text, "A")
  text = f:filter("\253")
  T.eq("still incomplete", text, "")
  text, replies = f:filter("\24B")
  T.eq("completed across three reads", text, "B")
  T.eq("and refused", replies, "\255\252\24")
  text = f:filter("x\255\250\24\1\255\240y")
  T.eq("subnegotiation stripped", text, "xy")
end

T.finish()
