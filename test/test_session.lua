-- Pins the command session's framing against the ways a prompt-delimited CLI can
-- desynchronize: a prompt split across reads, CRLF split across reads, a connect
-- banner with its own prompt, an echoing server, a reply that times out and then
-- arrives late, the RESET confirmation question, and queue priority/coalescing.
-- Pins synchronizing in particular: the session leaves guest mode with EXITGUEST,
-- tries each way of framing it, and is ready only on the controller's own answers,
-- never on a prompt that was coming anyway.
-- Also pins the Telnet filter that sits underneath it.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_session.lua)

local T = require("testlib")
local Local = require("c4_local")
local Session = require("tovi.session")
local TelnetFilter = require("tovi.telnet")

local sessions = 0

--- A session wired to a list of written commands. Each gets its own name, because
--- a session's timers are keyed by it.
local function newSession(opts)
  opts = opts or {}
  sessions = sessions + 1
  local h = { writes = {}, ready = 0, lost = {} }
  h.session = Session:new({
    name = opts.name or ("Test" .. sessions),
    write = function(data)
      h.writes[#h.writes + 1] = data
    end,
    onReady = function()
      h.ready = h.ready + 1
    end,
    onLost = function(reason)
      h.lost[#h.lost + 1] = reason
    end,
  })
  return h
end

local EXITED = "[SUCCESS]Exit guest.\r\nX4UH-CB> "

--- Answers a sync as a controller at a normal prompt does: EXITGUEST, then the CR.
local function answerSync(h)
  h.session:feed(EXITED)
  h.session:feed("X4UH-CB> ")
  Local.advance(400)
end

--- Opens a session and completes the sync.
local function openReady(h)
  h.session:open()
  answerSync(h)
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

T.section("Sync before the first command")
do
  local h = newSession()
  h.session:open()
  T.eq("leaves guest mode first", h.writes, { "EXITGUEST\r" })
  local r = capture(h.session:request("TOV GET STATUS"))
  -- The banner's prompt was coming anyway and proves nothing.
  h.session:feed("\r\nWelcome\r\nX4UH-CB> ")
  Local.advance(500)
  T.eq("a prompt alone does not make it ready", { h.ready, #h.writes }, { 0, 1 })
  h.session:feed(EXITED)
  T.eq("the controller's answer does, and a CR asks for a prompt", h.writes[2], "\r")
  T.eq("holds commands until synced", #h.writes, 2)
  h.session:feed("X4UH-CB> ")
  Local.advance(900)
  T.eq("ready once", h.ready, 1)
  T.eq("command sent after the line went quiet", h.writes[3], "TOV GET STATUS\r")
  h.session:feed("[SUCCESS]ok\r\nX4UH-CB> ")
  T.eq("reply not confused by the sync's prompts", r.lines, { "[SUCCESS]ok" })
end

T.section("Banner and answer in one read")
do
  local h = newSession()
  h.session:open()
  -- The prompt has no newline, so the answer to EXITGUEST joins the banner's prompt.
  h.session:feed("\r\nWelcome to X4UH-CB\r\nX4UH-CB> [SUCCESS]Exit guest.\r\nX4UH-CB> ")
  T.eq("the answer is found behind the banner's prompt", h.writes[2], "\r")
  h.session:feed("X4UH-CB> ")
  Local.advance(400)
  T.eq("ready", h.ready, 1)
end

T.section("Any verdict on EXITGUEST shows a working command line")
do
  local h = newSession()
  h.session:open()
  h.session:feed("[ERROR]Command not found.\r\nX4UH-CB> ")
  h.session:feed("X4UH-CB> ")
  Local.advance(400)
  T.eq("ready", h.ready, 1)
end

T.section("Only a prompt after the session's own CR counts")
do
  local h = newSession()
  h.session:open()
  h.session:feed(EXITED)
  Local.advance(1000)
  T.eq("not ready on the answer alone", h.ready, 0)
  h.session:feed("X4UH-CB> ")
  Local.advance(200)
  h.session:feed("X4UH-CB> ")
  Local.advance(200)
  T.eq("nor until the line has gone quiet", h.ready, 0)
  Local.advance(200)
  T.eq("then ready", h.ready, 1)
end

T.section("EXITGUEST is tried in each framing")
do
  local h = newSession()
  h.session:open()
  h.session:feed("X4UH-CB> ")
  Local.advance(900)
  T.eq("the documented form waits a second for its answer", h.writes, { "EXITGUEST\r" })
  Local.advance(200)
  T.eq("then the token with nothing after it", h.writes, { "EXITGUEST\r", "EXITGUEST" })
  T.eq("still not ready", h.ready, 0)
  h.session:feed(EXITED)
  T.eq("whichever is answered moves on to the prompt", h.writes[3], "\r")
  h.session:feed("X4UH-CB> ")
  Local.advance(1600)
  T.eq("ready", h.ready, 1)
end

T.section("A controller that never answers EXITGUEST but does answer a CR")
do
  local h = newSession()
  h.session:open()
  -- The first form earns a prompt and nothing else.
  h.session:feed("X4UH-CB> ")
  Local.advance(2100)
  T.eq("every framing was tried, then a bare CR", h.writes, { "EXITGUEST\r", "EXITGUEST", "\r" })
  h.session:feed("X4UH-CB> ")
  Local.advance(400)
  T.eq("its prompt is enough", h.ready, 1)
end

T.section("A slow controller's answers are not taken for each other")
do
  -- Leaving guest mode earns the answer and then a prompt for the CR after the
  -- token, as separate reads, half a second after the session wrote.
  local h = newSession()
  h.session:open()
  local r = capture(h.session:request("TOV GET STATUS"))
  Local.advance(500)
  h.session:feed(EXITED)
  h.session:feed("X4UH-CB> ")
  Local.advance(400)
  T.eq("the prompt already on its way does not make it ready", { h.ready, #h.writes }, { 0, 2 })
  Local.advance(100)
  h.session:feed("X4UH-CB> ")
  Local.advance(700)
  T.eq("nor does the next one, until the line has been quiet as long as the answer took", h.ready, 0)
  Local.advance(200)
  T.eq("then ready", h.ready, 1)
  h.session:feed("status\r\nX4UH-CB> ")
  T.eq("and the command gets its own reply", r.lines, { "status" })
end

T.section("An answer that arrives after the session stopped waiting for it")
do
  -- Three seconds per answer: both framings have gone unanswered and the bare CR
  -- is out when the first answer lands, and the CR's own answer is still owed.
  local h = newSession()
  h.session:open()
  local r = capture(h.session:request("TOV GET STATUS"))
  Local.advance(3000)
  T.eq("everything has been written", h.writes, { "EXITGUEST\r", "EXITGUEST", "\r" })
  h.session:feed(EXITED)
  Local.advance(2000)
  T.eq("its prompt does not make the session ready", { h.ready, #h.writes }, { 0, 3 })
  h.session:feed(EXITED)
  Local.advance(3200)
  T.eq("nor does the next, until the line has been quiet as long as an answer takes", h.ready, 0)
  Local.advance(200)
  T.eq("then ready, without starting over", { h.ready, h.writes[4] }, { 1, "TOV GET STATUS\r" })
  h.session:feed("status\r\nX4UH-CB> ")
  T.eq("and the command gets its own reply", r.lines, { "status" })
end

T.section("A reply still arriving keeps the line busy")
do
  local h = newSession()
  h.session:open()
  local r = capture(h.session:request("TOV GET STATUS"))
  h.session:feed(EXITED)
  h.session:feed("X4UH-CB> ")
  Local.advance(200)
  h.session:feed("====\r\nlate status")
  Local.advance(200)
  T.eq("not ready on data that has not reached its prompt", { h.ready, #h.writes }, { 0, 2 })
  h.session:feed("\r\n====\r\nX4UH-CB> ")
  Local.advance(400)
  T.eq("the command goes out after it", h.writes[3], "TOV GET STATUS\r")
  h.session:feed("[SUCCESS]ok\r\nX4UH-CB> ")
  T.eq("and gets its own reply", r.lines, { "[SUCCESS]ok" })
end

T.section("A prompt late in the wait still counts")
do
  local h = newSession()
  h.session:open()
  h.session:feed(EXITED)
  Local.advance(1900)
  h.session:feed("X4UH-CB> ")
  Local.advance(400)
  T.eq("ready", h.ready, 1)
  T.eq("without starting over", h.writes, { "EXITGUEST\r", "\r" })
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
  T.eq("resync sent, not the next command", h.writes[#h.writes], "EXITGUEST\r")
  -- The late status reply arrives, then the answers to the resync.
  h.session:feed("====\r\nlate status\r\n====\r\nX4UH-CB> ")
  answerSync(h)
  T.eq("next command sent after resync", h.writes[#h.writes], "TOV SET DEC 001 OUTPUT ON\r")
  h.session:feed("[SUCCESS]Set decoder 001 output on.\r\nX4UH-CB> ")
  T.eq("gets its own reply", second.lines, { "[SUCCESS]Set decoder 001 output on." })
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

T.section("A command line that executes nothing")
do
  -- In guest mode, with EXITGUEST unrecognized: a prompt on connect, then silence.
  local h = newSession()
  h.session:open()
  h.session:feed("X4UH-CB> ")
  Local.advance(12 * 1000)
  T.eq("never ready", h.ready, 0)
  T.eq("not lost before three attempts", h.lost, {})
  Local.advance(2 * 1000)
  T.eq("then reported as not answering", h.lost, { "The controller is not answering commands" })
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
  T.eq("the resync goes first", h.writes[#h.writes], "EXITGUEST\r")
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
  T.eq("reopening: the new sync starts once", { #h.writes - written, h.writes[#h.writes] }, { 1, "EXITGUEST\r" })
end

T.section("Output nobody asked for")
do
  local h = newSession()
  openReady(h)
  local log = require("lib.logging")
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
