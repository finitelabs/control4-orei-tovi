-- Pins the command session's framing against the ways a prompt-delimited CLI can
-- desynchronize: a prompt split across reads, CRLF split across reads, a connect
-- banner with its own prompt, an echoing server, a reply that times out and then
-- arrives late, the RESET confirmation question, and queue priority/coalescing.
-- Also pins the Telnet filter that sits underneath it.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_session.lua)

local T = require("testlib")
local Local = require("c4_local")
local Session = require("tovi.session")
local TelnetFilter = require("tovi.telnet")

--- A session wired to a list of written commands.
local function newSession(opts)
  opts = opts or {}
  local h = { writes = {}, ready = 0, lost = {} }
  h.session = Session:new({
    name = opts.name or "Test",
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

--- Opens a session and completes the sync with one prompt.
local function openReady(h)
  h.session:open()
  h.session:feed("X4UH-CB> ")
  Local.advance(400)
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
  T.eq("sends a bare CR", h.writes[1], "\r")
  local r = capture(h.session:request("TOV GET STATUS"))
  T.eq("holds commands until synced", #h.writes, 1)
  -- A banner and two prompts (banner prompt + reply to our CR).
  h.session:feed("\r\nWelcome\r\nX4UH-CB> ")
  Local.advance(100)
  h.session:feed("\r\nX4UH-CB> ")
  Local.advance(400)
  T.eq("ready once", h.ready, 1)
  T.eq("command sent after the line went quiet", h.writes[2], "TOV GET STATUS\r")
  h.session:feed("[SUCCESS]ok\r\nX4UH-CB> ")
  T.eq("reply not confused by the banner prompts", r.lines, { "[SUCCESS]ok" })
end

T.section("Banner prompt and CR reply in one read")
do
  local h = newSession()
  h.session:open()
  -- The prompt has no newline, so the reply to the sync CR joins the banner's prompt.
  h.session:feed("\r\nWelcome to X4UH-CB\r\nX4UH-CB> X4UH-CB> ")
  Local.advance(400)
  T.eq("ready", h.ready, 1)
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
  T.eq("resync CR sent, not the next command", h.writes[#h.writes], "\r")
  -- The late status reply and the prompt for our CR both arrive.
  h.session:feed("====\r\nlate status\r\n====\r\nX4UH-CB> ")
  h.session:feed("\r\nX4UH-CB> ")
  Local.advance(400)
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
    h.session:feed("X4UH-CB> ")
    Local.advance(400)
  end
  T.eq("lost once", h.lost, { "Controller stopped responding" })
  T.eq("pending command failed", pending.err, "Controller stopped responding")
  T.falsy("closed", h.session:isOpen())
  local after = capture(h.session:request("TOV GET STATUS"))
  T.eq("refuses new work while closed", after.err, "Not connected to the controller")
end

T.section("No prompt at all")
do
  local h = newSession()
  h.session:open()
  Local.advance(20 * 1000)
  T.eq("gives up after three sync attempts", h.lost, { "No prompt from the controller" })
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
  T.eq("escape doubles 0xFF", TelnetFilter.escape("\1\255\2"), "\1\255\255\2")
end

T.finish()
