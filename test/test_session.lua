-- Pins the command session's framing against the ways a prompt-delimited CLI can
-- desynchronize: a prompt split across reads, CRLF split across reads, a connect
-- banner with its own prompt, an echoing server, a reply that times out and then
-- arrives late, the RESET confirmation question, and queue priority/coalescing.
-- Pins synchronizing in particular: the session writes nothing until the
-- controller's greeting has arrived, then a bare CR, and is ready on the prompt
-- that answers it, or failing that on the status block that answers TOV GET
-- STATUS. EXITGUEST goes out with no CR behind it: to a connection that was
-- greeted and whose CR then drew nothing at all, as soon as that CR's wait runs
-- out, and otherwise only to a controller that drew nothing in two rounds of
-- both and one more CR. Once per connection, never on a connection the session
-- has been ready on, and the CR that ends its line follows a second later, or
-- at once behind the verdict. A verdict is the first thing said behind
-- EXITGUEST: one behind another command's echo is another client's. A connection
-- that closed on it rules it out until a command has been answered or ten
-- minutes have passed, and writing it rules out the early one for ten minutes,
-- unless the connection it was written on answered it alone and then answered a
-- command with that command's echo in front. That lifts only the ten minutes its
-- own EXITGUEST started: ten minutes already running when it was written, from
-- an earlier one that went unanswered or a connection that closed on one, start
-- again and run out, whatever a later connection is sent. Apart from that,
-- nothing a connection learned carries over to the next. A greeting whose prompt
-- comes only after the CR is read as one greeting, not as the CR's answer.
-- Pins reply pairing: once a connection has echoed a line the session typed,
-- with a command in flight, a reply is the output that opens with the echo of
-- the command in flight, and what another client of the controller's one
-- command line drew is passed over. A reply that turns up after its command
-- was given other output is reported as that. A command that starts like a
-- prompt is told from a prompt, and two commands that start alike are told from
-- each other, but for one case: a shorter command of 48 characters or more that
-- the one in flight starts with is what the echo of the one in flight would be
-- cut short, and is taken for it, unless it is one this session typed earlier
-- and is still owed the echo of.
-- The greeting, a bare CR's answer, an echo that arrives in pieces, a prompt that
-- trails its block, another client's blocks in the stream, and the answers to
-- EXITGUEST in guest mode and at a normal prompt are also fed in the bytes an
-- X4UH-CB on firmware 1.10.03 sent.
-- A command that waits in the queue or for its reply 2 s or more is logged at
-- Debug.
-- Also pins the Telnet filter that sits underneath it.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_session.lua)

local T = require("testlib")
local Local = require("c4_local")
local Fixtures = require("tovi_fixtures")
local Protocol = require("tovi.protocol")
local Session = require("tovi.session")
local TelnetFilter = require("tovi.telnet")
local log = require("lib.logging")

local sessions = 0

--- A session wired to a list of written commands. Each gets its own name, because
--- a session's timers are keyed by it.
local function newSession(opts)
  opts = opts or {}
  sessions = sessions + 1
  local h = { writes = {}, at = {}, ready = 0, answered = 0, lost = {} }
  h.session = Session:new({
    name = opts.name or ("Test" .. sessions),
    write = function(data)
      h.writes[#h.writes + 1] = data
      h.at[#h.writes] = Local.now()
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

local RULE = string.rep("=", 64)
--- What a controller prints on connect, behind its Telnet option requests.
local BANNER = "\r\n"
  .. RULE
  .. "\r\nWelcome To X4UH-CB Terminal Control System\r\nFW Version: 1.10.03\r\n"
  .. 'Type "HELP" For More Information\r\n'
  .. RULE
  .. "\r\nX4UH-CB> "
local EXITED = "[SUCCESS]Exit guest.\r\nX4UH-CB> "
--- A controller's verdict on EXITGUEST in guest mode. No prompt follows it.
local EXITED_BARE = "\r\n[SUCCESS]Exit guest.\r\n"
--- A controller's answer to a bare CR.
local CR_ANSWER = "\r\nX4UH-CB> "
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

--- How long EXITGUEST alone is given to draw its verdict before the CR that
--- ends its line, and how long the two together are given after that.
local EXIT_ALONE, EXIT_WAIT = 1000, 5000

--- Opens a session on a controller that sends nothing at all, not even a
--- greeting, up to EXITGUEST: two rounds of CR and status request, and one more CR.
local function openSilent(h)
  h.session:open()
  Local.advance(300)
  Local.advance(ROUND)
  Local.advance(ROUND)
  Local.advance(CR_WAIT)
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

--- A session's writes from one on, each with how long after `since` it went out.
local function timed(h, since, from)
  local out = {}
  for index = from or 1, #h.writes do
    out[#out + 1] = { h.at[index] - since, h.writes[index] }
  end
  return out
end

--- What a controller prints for a command: its echo, the reply, an empty line
--- and the prompt.
local function echoed(command, reply)
  return command .. "\r\n" .. reply .. "\r\n\r\nX4UH-CB> "
end

--- Opens a session on a controller that echoes what is typed, and has it answer
--- one command, so that the session has seen it echo.
local function openEchoing(h)
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  h.session:request("TOV GET GPIO 1 LEVEL")
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
end

--- Opens a session that is greeted and then sent nothing: a command line left
--- in guest mode. Returns with the bare CR out and its wait about to run out.
local function openGreeted(h)
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  Local.advance(CR_WAIT - 1)
end

T.section("Sync before the first command")
do
  local h = newSession()
  h.session:open()
  local r = capture(h.session:request("TOV GET STATUS"))
  T.eq("nothing is written on connect", h.writes, {})
  h.session:feed(BANNER:sub(1, -10))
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

T.section("The ordinary connect, write for write")
do
  -- On a command line that answers its CR, nothing but the CR and the commands
  -- is written, and each callback comes once, whether what is typed is echoed or not.
  for _, echo in ipairs({ true, false }) do
    local case = echo and "echoed: " or "not echoed: "
    local trace = {}
    local opened = Local.now()
    local function note(what)
      trace[#trace + 1] = { Local.now() - opened, what }
    end
    local session
    local replies = {
      ["\r"] = { 40, echo and "\r\nX4UH-CB> " or "X4UH-CB> " },
      ["TOV GET GPIO 1 LEVEL\r"] = { 60, "[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\nX4UH-CB> " },
      ["TOV GET DEC 999 STATUS\r"] = { 90, "[ERROR]Decoder 999 does not exist.\r\n\r\nX4UH-CB> " },
      -- Commands that start like a prompt, as one pasted with the prompt it was copied behind does.
      ["X4UH-CB> TOV GET STATUS\r"] = { 50, "[ERROR]Command not found.\r\n\r\nX4UH-CB> " },
      ["A>B\r"] = { 50, "[ERROR]Command not found.\r\n\r\nX4UH-CB> " },
    }
    sessions = sessions + 1
    session = Session:new({
      name = "Trace" .. sessions,
      write = function(data)
        note("write " .. data:gsub("\r", "<CR>"))
        local reply = replies[data]
        local text = (echo and data ~= "\r") and (data:sub(1, -2) .. "\r\n" .. reply[2]) or reply[2]
        C4:SetTimer(reply[1], function()
          session:feed(text)
        end)
      end,
      onReady = function()
        note("ready")
      end,
      onAnswered = function()
        note("answered")
      end,
      onLost = function(reason)
        note("lost " .. reason)
      end,
    })
    session:open()
    C4:SetTimer(100, function()
      session:feed(BANNER)
    end)
    for _, command in ipairs({
      "TOV GET GPIO 1 LEVEL",
      "TOV GET DEC 999 STATUS",
      "X4UH-CB> TOV GET STATUS",
      "A>B",
    }) do
      session:request(command):next(function(lines)
        note("resolved " .. table.concat(lines, "|"))
      end, function(err)
        note("rejected " .. err)
      end)
    end
    Local.advance(60 * 1000)
    T.eq(case .. "the CR 300 ms behind the greeting, ready 340 ms behind its prompt, each command in turn", trace, {
      { 400, "write <CR>" },
      { 780, "ready" },
      { 780, "write TOV GET GPIO 1 LEVEL<CR>" },
      { 840, "answered" },
      { 840, "resolved [SUCCESS]Get GPIO 01 real input level 1.|" },
      { 840, "write TOV GET DEC 999 STATUS<CR>" },
      { 930, "rejected Decoder 999 does not exist." },
      { 930, "write X4UH-CB> TOV GET STATUS<CR>" },
      { 980, "rejected Command not found." },
      { 980, "write A>B<CR>" },
      { 1030, "rejected Command not found." },
    })
    session:close("Done")
  end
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

T.section("An empty read is no output")
do
  local h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(200)
  h.session:feed("")
  Local.advance(100)
  T.eq("it does not hold the greeting's quiet open", h.writes, { "\r" })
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

T.section("A greeting that arrives alone behind the CR")
do
  -- It is printed whatever state the command line is in, so it shows nothing
  -- about one that then answers neither the CR nor the status request.
  local h = newSession()
  local opened = Local.now()
  h.session:open()
  Local.advance(300)
  Local.advance(100)
  h.session:feed(BANNER)
  local output = logged(function()
    Local.advance(ROUND + CR_WAIT - 100)
  end)
  T.eq("is not output that shows a command line", h.ready, 0)
  T.excludes("so the session does not go on with it", output, "continuing on what it did send")
  T.eq("it asks again, and that CR drawing nothing at all, sends EXITGUEST", timed(h, opened), {
    { 300, "\r" },
    { 300 + CR_WAIT, "TOV GET STATUS\r" },
    { 300 + ROUND, "\r" },
    { 300 + ROUND + CR_WAIT, "EXITGUEST" },
  })

  -- Behind the status request instead.
  h = newSession()
  opened = Local.now()
  h.session:open()
  Local.advance(300 + CR_WAIT + 100)
  h.session:feed(BANNER)
  Local.advance(STATUS_WAIT + CR_WAIT - 100)
  T.eq("nor behind the status request", { h.ready, timed(h, opened, 3) }, {
    0,
    { { 300 + ROUND, "\r" }, { 300 + ROUND + CR_WAIT, "EXITGUEST" } },
  })

  -- With output a command line printed, or a second prompt, it is not alone.
  local reply = "TOV FOO\r\n[ERROR]Command not found.\r\n\r\nX4UH-CB> "
  for _, case in ipairs({
    { "behind the CR, with another client's reply", 100, BANNER .. reply },
    { "behind the status request, with another client's reply", CR_WAIT + 100, BANNER .. reply },
    { "behind the status request, with a second prompt", CR_WAIT + 100, BANNER .. "X4UH-CB> " },
  }) do
    h = newSession()
    h.session:open()
    Local.advance(300 + case[2])
    h.session:feed(case[3])
    output = logged(function()
      Local.advance(ROUND - case[2] - 1)
      T.eq(case[1] .. ": both answers are still asked for", { h.ready, h.writes }, { 0, { "\r", "TOV GET STATUS\r" } })
      Local.advance(1)
    end)
    T.eq(case[1] .. ": then the session goes on with what it heard", { h.ready, exits(h) }, { 1, 0 })
    T.contains(case[1] .. ": and says so", output, "continuing on what it did send")
  end
end

T.section("A greeting that is finished behind the CR")
do
  -- The CR goes out once the line has been quiet for 300 ms. A greeting cut in
  -- two by more than that is finished behind the CR. Its rest is no answer to
  -- the CR and shows nothing, as the whole of it would not: what was left of it
  -- in front of the CR is read together with what follows.
  for _, cut in ipairs({ 69, 100, #BANNER - 11, #BANNER - 9 }) do
    local case = "cut after byte " .. cut .. ": "
    local h = newSession()
    local opened = Local.now()
    h.session:open()
    h.session:feed(BANNER:sub(1, cut))
    Local.advance(300)
    T.eq(case .. "the CR goes out on a greeting still without its prompt", h.writes, { "\r" })
    Local.advance(14)
    h.session:feed(BANNER:sub(cut + 1))
    local output = logged(function()
      Local.advance(ROUND + CR_WAIT - 14)
    end)
    T.eq(case .. "the greeting's own prompt, late, is not the CR's answer", h.ready, 0)
    T.excludes(case .. "nor output that shows a command line", output, "continuing on what it did send")
    T.eq(
      case .. "and the connection has been greeted: the next CR to draw nothing is followed by EXITGUEST",
      timed(h, opened),
      {
        { 300, "\r" },
        { 300 + CR_WAIT, "TOV GET STATUS\r" },
        { 300 + ROUND, "\r" },
        { 300 + ROUND + CR_WAIT, "EXITGUEST" },
      }
    )
  end

  -- At a normal prompt the CR's own answer follows the rest of the greeting.
  local head, rest = BANNER:sub(1, -10), "X4UH-CB> "
  local h = newSession()
  h.session:open()
  h.session:feed(head)
  Local.advance(300 + 14)
  h.session:feed(rest)
  Local.advance(26)
  h.session:feed(CR_ANSWER)
  Local.advance(339)
  T.eq("the CR is answered by the prompt behind the greeting's, 40 ms after it was written", h.ready, 0)
  Local.advance(1)
  T.eq("and the line must stay quiet as long as that took", { h.ready, h.writes }, { 1, { "\r" } })

  -- Both in one read.
  h = newSession()
  h.session:open()
  h.session:feed(head)
  Local.advance(300 + 14)
  h.session:feed(rest .. CR_ANSWER)
  Local.advance(314)
  T.eq("the rest of the greeting and the CR's answer in one read: the second prompt answers", { h.ready, h.writes }, {
    1,
    { "\r" },
  })

  -- What was in front of the CR is kept for that CR alone.
  h = newSession()
  h.session:open()
  h.session:feed(head)
  Local.advance(300 + ROUND)
  T.eq("a round that drew nothing is followed by another CR", h.writes, { "\r", "TOV GET STATUS\r", "\r" })
  h.session:feed(CR_ANSWER)
  Local.advance(300)
  T.eq("whose answer is not taken for the rest of a greeting", h.ready, 1)

  -- Output that is no greeting, left in front of the CR, changes nothing.
  h = newSession()
  h.session:open()
  h.session:feed("\r\n" .. RULE .. "\r\nnoise\r\n")
  Local.advance(300)
  h.session:feed("X4UH-CB> ")
  Local.advance(300)
  T.eq("output that is no greeting is not left in front of the CR's prompt", { h.ready, h.writes }, { 1, { "\r" } })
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
  -- An X4UH-CB answers a bare CR. Firmware that does not must still connect. A
  -- command line that executes echoes the CR even so, and that echo is what
  -- tells it from one in guest mode, which sends nothing at all.
  local h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  h.session:feed("\r\n")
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
  -- The CR's echo, without which a greeted connection is taken for guest mode.
  h.session:feed("\r\n")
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
  -- Prompts that are not the two answers still count in the end: no controller
  -- that prompts after the CR is refused.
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

  -- Behind the CR that follows two rounds of nothing, where silence would be
  -- followed by EXITGUEST: another client is typing at a prompt.
  h = newSession()
  h.session:open()
  Local.advance(300 + 2 * ROUND)
  Local.advance(1000)
  h.session:feed("\r\nX4UH-CB> TOV GET ")
  Local.advance(CR_WAIT - 1000)
  T.eq("nor behind the CR that EXITGUEST would have followed", { h.writes[#h.writes], exits(h) }, {
    "TOV GET STATUS\r",
    0,
  })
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
  T.eq("so two rounds of it and a CR lead to EXITGUEST", { h.ready, h.writes[#h.writes] }, { 0, "EXITGUEST" })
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
  -- One that does not greet either: the controller's rear RS-232 port, or a
  -- command line that waits to be spoken to.
  local h = newSession()
  h.session:open()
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
  Local.advance(1)
  T.eq("then once, alone: a command line in guest mode answers it without a CR", h.writes[6], "EXITGUEST")
  -- A prompt alone proves nothing here.
  h.session:feed("X4UH-CB> ")
  Local.advance(EXIT_ALONE - 1)
  T.eq("its verdict is given a second", { h.ready, #h.writes }, { 0, 6 })
  Local.advance(1)
  T.eq("then the CR that ends its line goes out, for a command line that reads whole lines", h.writes[7], "\r")
  h.session:feed("\r\nX4UH-CB> ")
  Local.advance(4000)
  T.eq("and the verdict is waited for again, a prompt still proving nothing", { h.ready, #h.writes }, { 0, 7 })
  local output = logged(function()
    h.session:feed(EXITED)
    T.eq("it is followed by the bare CR again", h.writes[8], "\r")
    h.session:feed("X4UH-CB> ")
    Local.advance(20 * 1000)
  end)
  T.eq("ready", h.ready, 1)
  T.contains("and the log says what it took", output, "was not answering until it was sent EXITGUEST")
  T.eq("having asked once", exits(h), 1)

  -- What arrived before EXITGUEST was written is no verdict on it: another
  -- connection left guest mode, and every connection is sent that verdict.
  h = newSession()
  h.session:open()
  Local.advance(300 + 2 * ROUND)
  Local.advance(1000)
  h.session:feed(EXITED_BARE)
  Local.advance(CR_WAIT - 1000)
  T.eq("EXITGUEST follows a CR that drew no prompt", h.writes[6], "EXITGUEST")
  Local.advance(100)
  h.session:feed("E")
  T.eq("a verdict that was there before it is not the verdict on it", #h.writes, 6)
  Local.advance(EXIT_ALONE - 100)
  T.eq("which is waited for until the second is up", { #h.writes, h.writes[7] }, { 7, "\r" })
end

T.section("A greeted connection whose CR draws nothing is sent EXITGUEST at once")
do
  -- A command line left in guest mode greets a new connection and then sends
  -- nothing at all, not even the echo of a CR.
  local h = newSession()
  local opened = Local.now()
  openGreeted(h)
  T.eq("not before the CR has had the whole of its wait", { h.ready, h.writes }, { 0, { "\r" } })
  Local.advance(1)
  T.eq("then alone, with no CR behind it", timed(h, opened), { { 300, "\r" }, { 300 + CR_WAIT, "EXITGUEST" } })
  -- As a controller in guest mode answers it: CR LF, the verdict, CR LF, no prompt.
  local output = logged(function()
    h.session:feed(EXITED_BARE)
    T.eq("the verdict is the answer: the CR goes out behind it, no prompt being waited for", h.writes[3], "\r")
    h.session:feed(CR_ANSWER)
    Local.advance(299)
    T.eq("the CR's prompt, and the quiet after it,", h.ready, 0)
    Local.advance(1)
  end)
  T.eq("make the session ready", h.ready, 1)
  T.eq("on a CR, EXITGUEST and a CR", h.writes, { "\r", "EXITGUEST", "\r" })
  T.contains(
    "and the log has the verdict",
    output,
    "was not answering until it was sent EXITGUEST, which it answered '[SUCCESS]Exit guest.'"
  )
  -- Written, it is ruled out on one unanswered CR for ten minutes, unless the
  -- connection it was written on bears the guess out: the verdict for EXITGUEST
  -- alone, and then a command that is answered.
  local r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("a command is answered on it", r.lines, { "[SUCCESS]Get GPIO 01 real input level 1.", "" })
  h.session:close("Connection closed by the controller")
  openGreeted(h)
  Local.advance(1)
  T.eq("and the next connection found that way is asked as soon", h.writes[#h.writes], "EXITGUEST")
  -- That one draws no verdict, and what another connection answers bears nothing out.
  Local.advance(EXIT_ALONE)
  h.session:close("Reconnecting")
  openReady(h)
  h.session:request("TOV GET STATUS")
  h.session:feed(STATUS)
  h.session:close("Reconnecting")
  openGreeted(h)
  Local.advance(1)
  T.eq(
    "a command answered on a later connection does not stand in for the verdict",
    h.writes[#h.writes],
    "TOV GET STATUS\r"
  )
  h.session:close("Reconnecting")
  h.session:forgetRefusal()

  -- The verdict without a command answered behind it.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  h.session:feed(EXITED_BARE)
  h.session:feed(CR_ANSWER)
  Local.advance(300)
  T.eq("ready on the verdict and the CR's prompt", h.ready, 1)
  h.session:close("Connection closed by the controller")
  openGreeted(h)
  Local.advance(1)
  T.eq("a verdict alone, no command having been answered behind it, does not lift the ten minutes", {
    h.writes[#h.writes],
    exits(h),
  }, { "TOV GET STATUS\r", 1 })

  -- The verdict, and a reply with no echo of its command in front of it: the
  -- first output to reach a prompt, which may be anybody's.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  h.session:feed(EXITED_BARE)
  h.session:feed(CR_ANSWER)
  Local.advance(300)
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed("[SUCCESS]Get GPIO 01 real input level 1.\r\nX4UH-CB> ")
  T.eq("a command answered with no echo in front of the reply", r.lines, { "[SUCCESS]Get GPIO 01 real input level 1." })
  h.session:close("Connection closed by the controller")
  openGreeted(h)
  Local.advance(1)
  T.eq("does not bear the verdict out", { h.writes[#h.writes], exits(h) }, { "TOV GET STATUS\r", 1 })

  -- The verdict only for the whole line: firmware that reads lines, or another
  -- client's verdict behind a prompt that was merely slow.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  Local.advance(EXIT_ALONE)
  h.session:feed(EXITED_BARE)
  h.session:feed(CR_ANSWER)
  Local.advance(300 + EXIT_ALONE)
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("ready, and answering, on a verdict that took the CR behind EXITGUEST", { h.ready, r.lines ~= nil }, { 1, true })
  h.session:close("Connection closed by the controller")
  openGreeted(h)
  Local.advance(1)
  T.eq("a second without a verdict rules it out whatever is answered afterwards", {
    h.writes[#h.writes],
    exits(h),
  }, { "TOV GET STATUS\r", 1 })

  -- The verdict, then a command that times out, then one that is answered.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  h.session:feed(EXITED_BARE)
  h.session:feed(CR_ANSWER)
  Local.advance(300)
  h.session:request("TOV GET STATUS", { timeoutMs = 1000 })
  Local.advance(1100)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("a command answered only after a resync", r.lines ~= nil, true)
  h.session:close("Connection closed by the controller")
  openGreeted(h)
  Local.advance(1)
  T.eq("is not the verdict borne out either", { h.writes[#h.writes], exits(h) }, { "TOV GET STATUS\r", 1 })
end

T.section("What rules EXITGUEST out on one unanswered CR")
do
  -- Anything at all behind the CR: a command line that executes echoes it.
  local h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  Local.advance(CR_WAIT - 1)
  h.session:feed("\r\n")
  Local.advance(1)
  T.eq("a CR LF and no more, a millisecond before", h.writes, { "\r", "TOV GET STATUS\r" })

  -- What another client is typing is echoed to every connection as it is typed,
  -- and guest mode echoes nothing: a line with no end yet is as good as a CR LF.
  for _, case in ipairs({ { "half a line another client has typed", "TOV GE" }, { "a single byte", "T" } }) do
    h = newSession()
    h.session:open()
    h.session:feed(BANNER)
    Local.advance(300)
    Local.advance(2000)
    h.session:feed(case[2])
    Local.advance(CR_WAIT - 2000)
    T.eq(case[1] .. ", with no line end", h.writes, { "\r", "TOV GET STATUS\r" })
  end

  -- No greeting: the serial port, or output that is not a controller's.
  h = newSession()
  h.session:open()
  Local.advance(300)
  Local.advance(CR_WAIT)
  T.eq("no greeting", h.writes, { "\r", "TOV GET STATUS\r" })

  -- A greeting that is only a prompt says nothing about what printed it.
  h = newSession()
  h.session:open()
  h.session:feed("X4UH-CB> ")
  Local.advance(300)
  Local.advance(CR_WAIT)
  T.eq("a greeting that is only a prompt", h.writes, { "\r", "TOV GET STATUS\r" })

  -- A greeting still without its prompt when the CR went out.
  h = newSession()
  h.session:open()
  h.session:feed(BANNER:sub(1, -10))
  Local.advance(300)
  Local.advance(CR_WAIT)
  T.eq("a greeting that never reached its prompt", h.writes, { "\r", "TOV GET STATUS\r" })

  -- A connection the session has been ready on: its CR was answered once.
  h = newSession()
  openReady(h)
  h.session:request("TOV GET STATUS", { timeoutMs = 1000 })
  Local.advance(1100)
  T.eq("a session that was ready resynchronizes with a CR", h.writes[#h.writes], "\r")
  Local.advance(CR_WAIT)
  T.eq("which, unanswered, is followed by the status request", { h.writes[#h.writes], exits(h) }, {
    "TOV GET STATUS\r",
    0,
  })

  -- A greeting on the connection before this one.
  h = newSession()
  openReady(h)
  h.session:close("Reconnecting")
  h.session:open()
  Local.advance(300)
  Local.advance(CR_WAIT)
  T.eq("no greeting but the last connection's", { h.writes[#h.writes], exits(h) }, { "TOV GET STATUS\r", 0 })

  -- EXITGUEST already written on this connection.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  h.session:forgetRefusal()
  Local.advance(EXIT_ALONE + EXIT_WAIT)
  h.session:forgetRefusal()
  T.eq("once it has been written, with the CR that ends its line and another", h.writes, {
    "\r",
    "EXITGUEST",
    "\r",
    "\r",
  })
  Local.advance(CR_WAIT)
  T.eq("it is not written on that connection again", h.writes[5], "TOV GET STATUS\r")
  Local.advance(STATUS_WAIT + 2 * ROUND)
  T.eq("however silent the connection stays", { exits(h), h.lost }, { 1, { NOT_ANSWERING } })
end

T.section("EXITGUEST on one unanswered CR that finds a normal prompt")
do
  -- A command line that was only busy for the 5.3 s. It echoes what it was sent
  -- meanwhile, and closes the connection once a CR has ended the line.
  local h = newSession()
  openGreeted(h)
  Local.advance(1)
  T.eq("EXITGUEST is out", h.writes[2], "EXITGUEST")
  h.session:feed("\r\nX4UH-CB> EXITGUEST")
  Local.advance(EXIT_ALONE - 1)
  T.eq("an echo is no verdict", #h.writes, 2)
  Local.advance(1)
  T.eq("so the CR that ends its line follows a second later", h.writes[3], "\r")
  h.session:feed("\r\n\r\nX4UH-CB> ")
  Local.advance(50)
  T.eq("an empty line and a prompt are no verdict either", { h.ready, #h.writes }, { 0, 3 })
  local output, blamed
  output = logged(function()
    blamed = h.session:transportLost()
    h.session:close("Connection closed by the controller")
  end)
  T.eq("the close that follows is put down to EXITGUEST", blamed, true)
  T.contains("in the log too", output, "closed within 5 s of the controller being asked to leave guest mode")

  -- The next connection is greeted and, being slow again, draws nothing for its CR.
  local written = #h.writes
  openGreeted(h)
  Local.advance(1)
  T.eq("the next connection is not sent it", h.writes[#h.writes], "TOV GET STATUS\r")
  h.session:feed(STATUS)
  Local.advance(5000)
  T.eq("and connects on its status", { h.ready, #h.writes - written, exits(h) }, { 1, 2, 1 })
  h.session:close("Reconnecting")
  -- Nor after two rounds of nothing, until a command has been answered.
  h.session:open()
  Local.advance(300 + 3 * ROUND)
  T.eq("nor is a connection that draws nothing at all", { exits(h), #h.lost }, { 1, 1 })

  -- An answered command lifts that, but not the ten minutes on the early one.
  openReady(h)
  h.session:request("TOV GET STATUS")
  h.session:feed(STATUS)
  h.session:close("Reconnecting")
  openGreeted(h)
  Local.advance(1)
  T.eq("once a command has been answered, a greeted connection still gets the status request first", {
    h.writes[#h.writes],
    exits(h),
  }, { "TOV GET STATUS\r", 1 })
  Local.advance(STATUS_WAIT + ROUND + CR_WAIT - 1)
  T.eq("and EXITGUEST only after two rounds and a CR", exits(h), 1)
  Local.advance(1)
  T.eq("as a connection that was never greeted does", { exits(h), h.writes[#h.writes] }, { 2, "EXITGUEST" })
  local again = Local.now()
  h.session:close("Reconnecting")

  -- Ten minutes after it was last written: each time it is, they start again.
  Local.advance(again + 10 * 60 * 1000 - Local.now() - (300 + CR_WAIT) - 1)
  openGreeted(h)
  Local.advance(1)
  T.eq("a millisecond short of ten minutes it is still the status request", h.writes[#h.writes], "TOV GET STATUS\r")
  h.session:close("Reconnecting")
  openGreeted(h)
  Local.advance(1)
  T.eq("after ten minutes it is EXITGUEST again", h.writes[#h.writes], "EXITGUEST")
  -- Or once the session is about to be attached to a different controller.
  Local.advance(EXIT_ALONE)
  h.session:close("Reconnecting")
  openGreeted(h)
  Local.advance(1)
  T.eq("which, unanswered, rules it out again", h.writes[#h.writes], "TOV GET STATUS\r")
  h.session:close("Reconnecting")
  h.session:forgetRefusal()
  openGreeted(h)
  Local.advance(1)
  T.eq("until the refusal is forgotten", h.writes[#h.writes], "EXITGUEST")
  h.session:close("Reconnecting")
  h.session:forgetRefusal()

  -- A close before the CR that ends its line is out.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  Local.advance(500)
  T.eq("a close half a second after EXITGUEST is put down to it", h.session:transportLost(), true)
  h.session:close("Connection closed by the controller")
  openReady(h)
  h.session:request("TOV GET STATUS")
  h.session:feed(STATUS)
  h.session:close("Reconnecting")
  openGreeted(h)
  Local.advance(1)
  T.eq("and rules it out on one unanswered CR, whatever is answered meanwhile", {
    h.writes[#h.writes],
    exits(h),
  }, { "TOV GET STATUS\r", 1 })

  -- How long after the CR that ended its line a close is still put down to it.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  Local.advance(EXIT_ALONE + 4500)
  T.eq("a close 4.5 s after the CR that ended its line is put down to it", h.session:transportLost(), true)
  h.session:close("Connection closed by the controller")

  h = newSession()
  openGreeted(h)
  Local.advance(1)
  Local.advance(EXIT_ALONE + 5500)
  output = logged(function()
    blamed = h.session:transportLost()
    h.session:close("Connection closed by the controller")
  end)
  T.eq("one 5.5 s after it is not", blamed, false)
  T.excludes("in the log either", output, "leave guest mode")
  written = #h.writes
  openGreeted(h)
  Local.advance(1)
  T.eq(
    "but a second without a verdict rules it out on one unanswered CR all the same",
    { #h.writes - written, h.writes[#h.writes] },
    { 2, "TOV GET STATUS\r" }
  )
  Local.advance(STATUS_WAIT + ROUND + CR_WAIT)
  T.eq("though not after two rounds and a CR, no connection having closed on it", {
    h.writes[#h.writes],
    exits(h),
  }, { "EXITGUEST", 2 })

  -- Ten minutes from a hang-up, nothing having been written since. A command
  -- answered meanwhile lifts what the hang-up ruled out after two rounds, so
  -- what is left is the ten minutes on the early one.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  Local.advance(EXIT_ALONE)
  h.session:feed("\r\n\r\nX4UH-CB> ")
  Local.advance(50)
  local hungUp = Local.now()
  h.session:transportLost()
  h.session:close("Connection closed by the controller")
  openReady(h)
  h.session:request("TOV GET STATUS")
  h.session:feed(STATUS)
  h.session:close("Reconnecting")
  Local.advance(hungUp + 10 * 60 * 1000 - Local.now() - (300 + CR_WAIT) - 1)
  openGreeted(h)
  Local.advance(1)
  T.eq(
    "a millisecond short of ten minutes after a hang-up it is still the status request",
    h.writes[#h.writes],
    "TOV GET STATUS\r"
  )
  h.session:close("Reconnecting")
  openGreeted(h)
  Local.advance(1)
  T.eq("and after them EXITGUEST again", h.writes[#h.writes], "EXITGUEST")
  h.session:close("Reconnecting")
  h.session:forgetRefusal()

  -- A command line that was busy for another client, whose command is answered
  -- in the second after EXITGUEST, and which gets to this connection's input
  -- six seconds later. Every connection is sent that echo and that verdict.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  Local.advance(150)
  h.session:feed("TOV GET GPIO 1 LEVEL\r\n[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\nX4UH-CB> ")
  T.eq("another client's verdict is not taken for the verdict on EXITGUEST", { #h.writes, h.ready }, { 2, 0 })
  Local.advance(EXIT_ALONE - 150)
  T.eq("so the CR that ends its line goes out when the second is up", { #h.writes, h.writes[3] }, { 3, "\r" })
  Local.advance(5150)
  h.session:feed("\r\nX4UH-CB> EXITGUEST\r\n\r\nX4UH-CB> ")
  Local.advance(28)
  output = logged(function()
    blamed = h.session:transportLost()
    h.session:close("Connection closed by the controller")
  end)
  T.eq("a hang-up more than 5 s after that CR is not put down to it", blamed, false)
  T.excludes("nor in the log", output, "leave guest mode")
  T.eq("and the session was never ready on another client's prompt", h.ready, 0)
  openGreeted(h)
  Local.advance(1)
  T.eq("but EXITGUEST was written: the next connection found silent is asked for its status", {
    h.writes[#h.writes],
    exits(h),
  }, { "TOV GET STATUS\r", 1 })

  -- A verdict for EXITGUEST alone, from a command line that then hangs up: the
  -- CR written behind the verdict is the one that ends EXITGUEST's line.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  Local.advance(EXIT_ALONE)
  T.eq("a connection on which EXITGUEST went a second without a verdict", h.writes, { "\r", "EXITGUEST", "\r" })
  h.session:close("Reconnecting")
  h.session:forgetRefusal()
  openGreeted(h)
  Local.advance(1)
  Local.advance(900)
  h.session:feed(EXITED_BARE)
  T.eq("on the next, the CR behind a verdict that took 900 ms", { #h.writes, h.writes[6] }, { 6, "\r" })
  Local.advance(4900)
  T.eq("a close 4.9 s after that CR, 5.8 s after EXITGUEST, is put down to it", h.session:transportLost(), true)
  h.session:close("Connection closed by the controller")

  -- A verdict that comes when EXITGUEST's line has been ended already.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  Local.advance(EXIT_ALONE)
  Local.advance(4000)
  h.session:feed(EXITED_BARE)
  T.eq("the bare CR behind a verdict that came 4 s after the CR that ended the line", { #h.writes, h.writes[4] }, {
    4,
    "\r",
  })
  Local.advance(1500)
  T.eq(
    "is not that CR: a close 5.5 s after the line was ended is not put down to EXITGUEST",
    h.session:transportLost(),
    false
  )
  h.session:close("Connection closed by the controller")

  -- Closed from this side inside the second: a reconnect the operator asked for.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  Local.advance(500)
  T.eq("EXITGUEST is out, and its verdict still waited for", h.writes, { "\r", "EXITGUEST" })
  h.session:close("Reconnecting")
  openGreeted(h)
  Local.advance(1)
  T.eq("a connection the driver closes itself half a second later rules it out as well", {
    h.writes[#h.writes],
    exits(h),
  }, { "TOV GET STATUS\r", 1 })

  -- A working connection that drops rules nothing out.
  h = newSession()
  openReady(h)
  T.eq("an ordinary drop is not put down to EXITGUEST", h.session:transportLost(), false)
  h.session:close("Connection closed by the controller")
  openGreeted(h)
  Local.advance(1)
  T.eq("and the next connection, found silent, is sent it on its first unanswered CR", h.writes[#h.writes], "EXITGUEST")
  -- Nor does the drop, a minute on, of a connection that left guest mode.
  h.session:feed(EXITED_BARE)
  h.session:feed(CR_ANSWER)
  Local.advance(300)
  local r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("guest mode is left and a command answered", { h.ready, r.lines ~= nil }, { 2, true })
  Local.advance(60 * 1000)
  T.eq("its drop a minute later is not put down to EXITGUEST either", h.session:transportLost(), false)
  h.session:close("Connection closed by the controller")
  openGreeted(h)
  Local.advance(1)
  T.eq("and the connection after it is sent EXITGUEST as soon", { h.writes[#h.writes], exits(h) }, { "EXITGUEST", 2 })
  -- That one too gives its verdict and answers a command, and then hangs up.
  h.session:feed(EXITED_BARE)
  h.session:feed(CR_ANSWER)
  Local.advance(300)
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("a verdict and an answered command again", { h.ready, r.lines ~= nil }, { 3, true })
  Local.advance(1000)
  T.eq("a close a second later is put down to EXITGUEST, ready or not", h.session:transportLost(), true)
  h.session:close("Connection closed by the controller")
  openReady(h)
  h.session:request("TOV GET STATUS")
  h.session:feed(STATUS)
  h.session:close("Reconnecting")
  openGreeted(h)
  Local.advance(1)
  T.eq("and rules it out on one unanswered CR, though a verdict had been taken and a command answered", {
    h.writes[#h.writes],
    exits(h),
  }, { "TOV GET STATUS\r", 2 })
  h.session:close("Reconnecting")
  h.session:forgetRefusal()

  -- The same while still synchronizing behind the verdict.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  h.session:feed(EXITED_BARE)
  Local.advance(50)
  T.eq("a close 50 ms behind the verdict is put down to EXITGUEST", h.session:transportLost(), true)
  h.session:close("Connection closed by the controller")
  openReady(h)
  h.session:request("TOV GET STATUS")
  h.session:feed(STATUS)
  h.session:close("Reconnecting")
  openGreeted(h)
  Local.advance(1)
  T.eq("and rules it out on one unanswered CR as well", { h.writes[#h.writes], exits(h) }, { "TOV GET STATUS\r", 1 })
  h.session:close("Reconnecting")
  h.session:forgetRefusal()
end

T.section("A hang-up on EXITGUEST, and then guest mode, inside ten minutes")
do
  local GPIO, LEVEL = "TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."

  --- Leaves guest mode from a connection that is ruled out of EXITGUEST on one
  --- unanswered CR: two rounds of CR and status request, one more CR, EXITGUEST,
  --- its verdict, and then a command answered with its echo in front.
  local function leaveSlowly(h)
    local exitsBefore = exits(h)
    h.session:open()
    h.session:feed(BANNER)
    Local.advance(300 + CR_WAIT)
    T.eq("the next connection, silent, is asked for its status first", h.writes[#h.writes], "TOV GET STATUS\r")
    Local.advance(STATUS_WAIT + ROUND + CR_WAIT)
    T.eq("and sent EXITGUEST after two rounds and a CR", { h.writes[#h.writes], exits(h) - exitsBefore }, {
      "EXITGUEST",
      1,
    })
    local written = Local.now()
    h.session:feed(EXITED_BARE)
    h.session:feed(CR_ANSWER)
    Local.advance(400)
    local r = capture(h.session:request(GPIO))
    h.session:feed(echoed(GPIO, LEVEL))
    T.eq("which leaves guest mode: a verdict for it alone, and a command answered behind its echo", {
      h.session:isReady(),
      r.lines,
    }, { true, { LEVEL, "" } })
    return written
  end

  -- A command line that reads nothing for the first seconds of a connection, so
  -- that the CR is lost on it, and is at its prompt for what follows.
  local h = newSession()
  local began = Local.now()
  openGreeted(h)
  Local.advance(1)
  T.eq("EXITGUEST goes out on the first connection's unanswered CR", timed(h, began), {
    { 300, "\r" },
    { 300 + CR_WAIT, "EXITGUEST" },
  })
  h.session:feed("EXITGUEST")
  Local.advance(EXIT_ALONE)
  h.session:feed("\r\n\r\nX4UH-CB> ")
  Local.advance(28)
  T.eq("and finds a normal prompt: the connection is closed on it", h.session:transportLost(), true)
  h.session:close("Connection closed by the controller")
  Local.advance(2000)
  -- The next connection loses its CR the same way and connects on its status.
  openGreeted(h)
  Local.advance(1)
  T.eq("the next connection is asked for its status", h.writes[#h.writes], "TOV GET STATUS\r")
  h.session:feed("TOV GET STATUS\r\n" .. STATUS)
  Local.advance(5100)
  local r = capture(h.session:request(GPIO))
  h.session:feed(echoed(GPIO, LEVEL))
  T.eq("and answers commands", { h.session:isReady(), r.lines }, { true, { LEVEL, "" } })
  -- A minute in, another client leaves the command line in guest mode. Nothing
  -- is answered any more, and the session gives the connection up.
  Local.advance(began + 60 * 1000 - Local.now())
  h.session:request("TOV GET STATUS")
  Local.advance(5000 + 3 * ROUND)
  T.eq("a connection that guest mode silences is given up", { h.lost, exits(h) }, { { NOT_ANSWERING }, 1 })
  Local.advance(2000)
  local slow = leaveSlowly(h)
  -- Five minutes in the connection drops, and the one after it loses its CR again.
  Local.advance(began + 300 * 1000 - Local.now())
  T.eq("a drop minutes later is not put down to EXITGUEST", h.session:transportLost(), false)
  h.session:close("Connection reset")
  Local.advance(2000)
  openGreeted(h)
  Local.advance(1)
  T.eq("guest mode left since does not bring EXITGUEST back on one unanswered CR, five minutes after the hang-up", {
    h.writes[#h.writes],
    exits(h),
    (Local.now() - began) / 1000,
  }, { "TOV GET STATUS\r", 2, 307.6 })
  h.session:feed("TOV GET STATUS\r\n" .. STATUS)
  Local.advance(5100)
  T.eq("and that connection is ready on its status", h.session:isReady(), true)
  h.session:close("Reconnecting")
  -- Ten minutes from the hang-up are not enough either: EXITGUEST was written since.
  Local.advance(began + 6628 + 10 * 60 * 1000 - Local.now())
  openGreeted(h)
  Local.advance(1)
  T.eq("ten minutes after the hang-up it is still the status request", h.writes[#h.writes], "TOV GET STATUS\r")
  h.session:close("Reconnecting")
  Local.advance(slow + 10 * 60 * 1000 - Local.now() - (300 + CR_WAIT) - 1)
  openGreeted(h)
  Local.advance(1)
  T.eq(
    "and a millisecond short of ten minutes after EXITGUEST was last written",
    h.writes[#h.writes],
    "TOV GET STATUS\r"
  )
  h.session:close("Reconnecting")
  openGreeted(h)
  Local.advance(1)
  T.eq("after them it is EXITGUEST again", { h.writes[#h.writes], exits(h) }, { "EXITGUEST", 3 })
  h.session:close("Reconnecting")
  h.session:forgetRefusal()

  -- The same with no hang-up to go by: EXITGUEST on one unanswered CR that
  -- drew nothing, on a connection the driver then closed itself.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  Local.advance(500)
  T.eq("EXITGUEST is out, unanswered", h.writes, { "\r", "EXITGUEST" })
  h.session:close("Reconnecting")
  leaveSlowly(h)
  h.session:close("Connection reset")
  openGreeted(h)
  Local.advance(1)
  T.eq("guest mode left since does not make up for an EXITGUEST that went unanswered before it", {
    h.writes[#h.writes],
    exits(h),
  }, { "TOV GET STATUS\r", 2 })
  h.session:close("Reconnecting")
  h.session:forgetRefusal()

  -- With nothing ruled out when it is written, EXITGUEST after two rounds and a
  -- CR is borne out as one on the first unanswered CR is.
  h = newSession()
  h.session:open()
  Local.advance(300 + 2 * ROUND + CR_WAIT)
  T.eq("a connection that is not greeted is sent EXITGUEST after two rounds and a CR", h.writes[#h.writes], "EXITGUEST")
  h.session:feed(EXITED_BARE)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  r = capture(h.session:request(GPIO))
  h.session:feed(echoed(GPIO, LEVEL))
  T.eq("it leaves guest mode and answers a command", r.lines, { LEVEL, "" })
  h.session:close("Connection reset")
  openGreeted(h)
  Local.advance(1)
  T.eq("and the next connection found silent is sent EXITGUEST on its first unanswered CR", {
    h.writes[#h.writes],
    exits(h),
  }, { "EXITGUEST", 2 })
  h.session:close("Reconnecting")
  h.session:forgetRefusal()
end

T.section("The verdict on EXITGUEST")
do
  -- In pieces, the line cut in two.
  local h = newSession()
  openGreeted(h)
  Local.advance(1)
  h.session:feed("\r\n[SUCCESS]Exit gu")
  T.eq("half a verdict is not one", #h.writes, 2)
  local output = logged(function()
    h.session:feed("est.\r\n")
    T.eq("the whole line is", h.writes[3], "\r")
    h.session:feed(CR_ANSWER)
    Local.advance(300)
  end)
  T.eq("ready", h.ready, 1)
  T.contains("with the verdict whole in the log", output, "which it answered '[SUCCESS]Exit guest.'")

  -- With nothing in front of it.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  h.session:feed("[SUCCESS]Exit gu")
  T.eq("nor is the start of a first line", #h.writes, 2)
  output = logged(function()
    h.session:feed("est.\r")
    T.eq("which is whole at its CR", h.writes[3], "\r")
    h.session:feed("\n" .. CR_ANSWER)
    Local.advance(300)
  end)
  T.eq("ready", h.ready, 1)
  T.contains("with that verdict whole in the log too", output, "which it answered '[SUCCESS]Exit guest.'")
  T.eq("EXITGUEST stays written for the life of the connection", h.session._exitTried, true)

  -- As the API reference shows it, with a prompt behind it.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  h.session:feed(EXITED)
  T.eq("a verdict with a prompt behind it is followed by the CR as well", h.writes[3], "\r")
  h.session:feed(CR_ANSWER)
  Local.advance(300)
  T.eq("ready", { h.ready, #h.writes }, { 1, 3 })

  -- From a command line that reads whole lines: after the CR, not before it.
  for _, late in ipairs({ 500, 3000 }) do
    local case = late .. " ms after the CR: "
    h = newSession()
    openGreeted(h)
    Local.advance(1)
    Local.advance(EXIT_ALONE)
    T.eq(case .. "the CR that ends the line is out", h.writes, { "\r", "EXITGUEST", "\r" })
    Local.advance(late)
    h.session:feed(EXITED_BARE)
    T.eq(case .. "the verdict is followed by a bare CR at once", h.writes[4], "\r")
    h.session:feed(CR_ANSWER)
    Local.advance(300 + EXIT_ALONE + late - 1)
    T.eq(case .. "the line must stay quiet as long as the verdict took", h.ready, 0)
    Local.advance(1)
    T.eq(case .. "then ready", { h.ready, #h.writes }, { 1, 4 })
  end

  -- Not at all.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  h.session:feed("X4UH-CB> ")
  Local.advance(EXIT_ALONE)
  h.session:feed("\r\nX4UH-CB> ")
  Local.advance(EXIT_WAIT - 1)
  T.eq("a prompt alone is no verdict, before the CR or after it", { h.ready, #h.writes }, { 0, 3 })
  Local.advance(1)
  T.eq("so the bare CR is tried again once the verdict has had its 5 s", h.writes[4], "\r")
  output = logged(function()
    h.session:feed(CR_ANSWER)
    Local.advance(300)
  end)
  T.eq("and its prompt is enough", h.ready, 1)
  T.contains("the log says it was not acknowledged", output, "which it did not acknowledge")

  -- Cut in two by the CR that ends EXITGUEST's line.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  Local.advance(EXIT_ALONE - 10)
  h.session:feed("\r\n[SUCCESS]Exit gu")
  Local.advance(10)
  T.eq("half a verdict when the second is up: the CR that ends the line goes out", h.writes, {
    "\r",
    "EXITGUEST",
    "\r",
  })
  Local.advance(10)
  output = logged(function()
    h.session:feed("est.\r\n")
    T.eq("the other half, behind that CR, completes it: the bare CR follows at once", { #h.writes, h.writes[4] }, {
      4,
      "\r",
    })
    h.session:feed(CR_ANSWER)
    Local.advance(300 + EXIT_ALONE + 10)
  end)
  T.eq("ready", h.ready, 1)
  T.contains("with the verdict whole in the log", output, "which it answered '[SUCCESS]Exit guest.'")

  -- The verdict is the first one. Another client's reply, its echo gone by
  -- before the CR was written, opens with a line that reads like one too.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  local written = Local.now()
  Local.advance(50)
  output = logged(function()
    h.session:feed(EXITED_BARE)
    Local.advance(40)
    h.session:feed(CR_ANSWER)
    Local.advance(100)
    h.session:feed("[SUCCESS]Set decoder 002 audio from encoder 001.\r\n\r\nX4UH-CB> ")
    Local.advance(10)
    h.session:feed("\r\n")
    Local.advance(349)
    T.eq("a later line that reads like a verdict keeps the line busy", h.ready, 0)
    Local.advance(1)
  end)
  T.eq("but is not the verdict: the quiet asked for is still the 50 ms the first one took, and 300", {
    h.ready,
    Local.now() - written,
  }, { 1, 550 })
  T.contains("and the log has the first", output, "which it answered '[SUCCESS]Exit guest.'")
  T.excludes("not the other client's", output, "Set decoder 002")

  -- Behind the echo of EXITGUEST itself, as a command line that executes it
  -- at its prompt would print it.
  h = newSession()
  openGreeted(h)
  Local.advance(1)
  h.session:feed("EXITGUEST")
  Local.advance(EXIT_ALONE)
  h.session:feed("\r\n[SUCCESS]Exit guest.\r\n\r\nX4UH-CB> ")
  T.eq("a verdict behind the echo of EXITGUEST is the verdict on it", { #h.writes, h.writes[4] }, { 4, "\r" })

  -- Behind anything else it is the reply to another client's command: every
  -- connection is sent the echo and the output of every other one's commands.
  for _, case in ipairs({
    { "another command's echo", "TOV FOO\r\n[ERROR]Command not found.\r\n" },
    {
      "another command typed behind the echo of EXITGUEST",
      "\r\nX4UH-CB> EXITGUESTTOV FOO\r\n[ERROR]Command not found.\r\n",
    },
    { "a block", RULE .. "\r\n[SUCCESS]not a verdict\r\n" },
  }) do
    h = newSession()
    openGreeted(h)
    Local.advance(1)
    Local.advance(200)
    h.session:feed(case[2])
    T.eq("a verdict behind " .. case[1] .. " is not: no CR goes out behind it", #h.writes, 2)
    h.session:feed("\r\nX4UH-CB> ")
    Local.advance(EXIT_ALONE - 200 - 1)
    T.eq("a verdict behind " .. case[1] .. ": nor with its prompt", { #h.writes, h.ready }, { 2, 0 })
    Local.advance(1)
    T.eq("a verdict behind " .. case[1] .. ": the CR waits for the second to be up", h.writes[3], "\r")
  end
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
  Local.advance(EXIT_ALONE - 1)
  T.eq("the verdict is waited for", #h.writes, 6)
  Local.advance(1)
  T.eq("then the CR that ends its line goes out", h.writes[7], "\r")
  Local.advance(EXIT_WAIT - 1)
  T.eq("and the verdict is waited for again", #h.writes, 7)
  Local.advance(1)
  T.eq("then the bare CR is tried again", h.writes[8], "\r")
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

T.section("EXITGUEST as a controller in guest mode answers it")
do
  -- CR LF, the verdict, CR LF, and no prompt. A CR then draws CR LF and a prompt.
  local h = newSession()
  openSilent(h)
  T.eq("EXITGUEST goes out alone", h.writes[6], "EXITGUEST")
  h.session:feed(EXITED_BARE)
  T.eq("the verdict is followed by a bare CR", h.writes[7], "\r")
  local output = logged(function()
    h.session:feed(CR_ANSWER)
    Local.advance(400)
  end)
  T.eq("whose prompt makes the session ready", { h.ready, #h.writes }, { 1, 7 })
  T.contains(
    "and the log has the verdict",
    output,
    "was not answering until it was sent EXITGUEST, which it answered '[SUCCESS]Exit guest.'"
  )

  -- Where nothing follows the CR, the session goes on to the status request.
  h = newSession()
  openSilent(h)
  h.session:feed(EXITED_BARE)
  Local.advance(CR_WAIT - 1)
  T.eq("a CR behind the verdict that draws nothing is waited on", { h.ready, #h.writes }, { 0, 7 })
  Local.advance(1)
  T.eq("then the status is asked for", h.writes[8], "TOV GET STATUS\r")
  h.session:feed(STATUS)
  Local.advance(5000)
  T.eq("and its block is enough", { h.ready, exits(h) }, { 1, 1 })

  -- Another connection left guest mode: every connection is sent the verdict.
  h = newSession()
  openReady(h)
  h.session:feed(EXITED_BARE)
  local r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed("TOV GET GPIO 1 LEVEL\r\n[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\nX4UH-CB> ")
  T.eq("a verdict nobody here asked for is not part of the next reply", r.lines, {
    "[SUCCESS]Get GPIO 01 real input level 1.",
    "",
  })
end

T.section("EXITGUEST as a controller at a normal prompt answers it")
do
  -- The echo as it is typed, then for the CR an empty line, a prompt, and the
  -- connection closed.
  local h = newSession()
  openSilent(h)
  h.session:feed("EXITGUEST")
  Local.advance(EXIT_ALONE)
  T.eq("the CR that ends its line follows a second later", h.writes[7], "\r")
  h.session:feed("\r\n\r\nX4UH-CB> ")
  Local.advance(50)
  T.eq("an echo and a prompt are no verdict", { h.ready, #h.writes }, { 0, 7 })
  local output, blamed
  output = logged(function()
    blamed = h.session:transportLost()
    h.session:close("Connection closed by the controller")
  end)
  T.eq("and the close that follows is put down to EXITGUEST", blamed, true)
  T.contains("in the log too", output, "closed within 5 s of the controller being asked to leave guest mode")
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  T.eq("the next connection is ready on its CR's prompt, with no EXITGUEST", { h.ready, exits(h) }, { 1, 1 })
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
  T.eq("only the CR that ends its line is written while the verdict is on its way", {
    #h.writes,
    h.writes[7],
  }, { 7, "\r" })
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
  Local.advance(EXIT_ALONE + EXIT_WAIT)
  T.eq("the CR that ends its line and the bare CR are out", { h.writes[7], h.writes[8], #h.writes }, {
    "\r",
    "\r",
    8,
  })
  Local.advance(1000)
  h.session:feed(EXITED)
  h.session:feed("X4UH-CB> ")
  Local.advance(7200)
  T.eq("the line must stay quiet as long as the verdict took", { h.ready, #h.writes }, { 0, 8 })
  Local.advance(200)
  T.eq("then ready, without starting over", { h.ready, h.writes[9] }, { 1, "TOV GET STATUS\r" })
  h.session:feed(STATUS)
  T.eq("and the command gets its own reply", r.lines ~= nil, true)
  T.eq("having asked once", exits(h), 1)

  -- The late verdict and the CR's prompt in one read.
  h = newSession()
  openSilent(h)
  Local.advance(EXIT_ALONE + EXIT_WAIT)
  Local.advance(1000)
  h.session:feed("[SUCCESS]Exit guest.\r\nX4UH-CB> \r\nX4UH-CB> ")
  Local.advance(7400)
  T.eq("the prompt behind a late verdict answers the CR", { h.ready, #h.writes }, { 1, 8 })
end

T.section("A connection that closes just after EXITGUEST")
do
  -- What a real X4UH-CB did to a driver that opened with EXITGUEST.
  local h = newSession()
  openSilent(h)
  T.eq("EXITGUEST is out", h.writes[#h.writes], "EXITGUEST")
  Local.advance(EXIT_ALONE)
  T.eq("and the CR that ends its line", h.writes[#h.writes], "\r")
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
  -- Not what an X4UH-CB does: one that hangs up at a normal prompt prints no verdict.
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
  -- Still synchronizing, five seconds after the CR that ended its line.
  local h = newSession()
  openSilent(h)
  Local.advance(EXIT_ALONE + 5000)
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
  -- The first 80 characters of the greeting: its rule, and the start of its first line.
  T.contains("and what the controller had sent", output, "having sent '" .. RULE .. " Welcome To X'")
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

T.section("A slow command is logged at Debug")
do
  local h = newSession()
  openReady(h)
  local level = log:getLogLevel()
  log:setLogLevel("4 - Debug")
  local output = logged(function()
    h.session:request("TOV GET GPIO 1 LEVEL")
    Local.advance(1900)
    h.session:feed("[SUCCESS]Get GPIO 01 real input level 1.\r\nX4UH-CB> ")
    h.session:request("TOV GET STATUS")
    h.session:request("TOV GET GPIO 2 LEVEL")
    Local.advance(2500)
    h.session:feed("status\r\nX4UH-CB> ")
    h.session:feed("[SUCCESS]Get GPIO 02 real input level 0.\r\nX4UH-CB> ")
  end)
  log:setLogLevel(level)
  T.excludes("a command answered inside 2 s is not", output, "'TOV GET GPIO 1 LEVEL'")
  T.contains(
    "one answered after 2.5 s is",
    output,
    "Slow controller command 'TOV GET STATUS': 0.0 s in the queue, 2.5 s in flight"
  )
  T.contains(
    "and so is one that waited behind it",
    output,
    "Slow controller command 'TOV GET GPIO 2 LEVEL': 2.5 s in the queue, 0.0 s in flight"
  )
  local quiet = logged(function()
    h.session:request("TOV GET STATUS")
    Local.advance(2500)
    h.session:feed("status\r\nX4UH-CB> ")
  end)
  T.excludes("below Debug, nothing", quiet, "Slow controller command")
  log:setLogLevel("4 - Debug")
  local timedOut = logged(function()
    h.session:request("TOV GET GPIO 3 LEVEL", { timeoutMs = 3000 })
    Local.advance(3000)
  end)
  log:setLogLevel(level)
  T.contains(
    "one that times out is too, for as long as it was in flight",
    timedOut,
    "Slow controller command 'TOV GET GPIO 3 LEVEL': 0.0 s in the queue, 3.0 s in flight"
  )

  h = newSession()
  openReady(h)
  local code = "TOV SET DEC 001 IR SEND" .. (" 0030 0010"):rep(60)
  log:setLogLevel("4 - Debug")
  local long = logged(function()
    h.session:request(code, { timeoutMs = 3000 })
    Local.advance(3000)
  end)
  log:setLogLevel(level)
  T.contains("a long one is named by its start", long, "Slow controller command '" .. code:sub(1, 80) .. "'")
  T.contains("when it draws no answer, too", long, "did not answer '" .. code:sub(1, 80) .. "'")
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

T.section("A controller's echo in pieces, and a prompt that trails its block")
do
  local h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  T.eq("a bare CR after the greeting", h.writes, { "\r" })
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  T.eq("is answered CR LF and a prompt, which makes the session ready", h.ready, 1)

  local r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed("TOV ")
  h.session:feed("GET GPIO 1 LEVEL\r\n[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\nX4UH-CB> ")
  T.eq("an echo split over two reads is dropped", r.lines, { "[SUCCESS]Get GPIO 01 real input level 1.", "" })

  r = capture(h.session:request("TOV GET GPIO 1 STATUS"))
  for _, read in ipairs({
    "TOV GE",
    "T",
    " GP",
    "IO 1 STATUS\r\n\r\n" .. RULE .. "\r\n              X4UH-CB GPIO Info\r\n",
    "              FW Version: 1.10.03\r\n\r\nGPIO   DIR    Set   Get\r\n01     In     -     1\r\n",
    RULE .. "\r\n",
  }) do
    h.session:feed(read)
  end
  Local.advance(300)
  T.eq("a block is not a reply until its prompt has come", r.lines, nil)
  h.session:feed(CR_ANSWER)
  T.eq("300 ms later, behind an empty line", r.lines, {
    RULE,
    "              X4UH-CB GPIO Info",
    "              FW Version: 1.10.03",
    "",
    "GPIO   DIR    Set   Get",
    "01     In     -     1",
    RULE,
    "",
  })

  -- The line under a status block's baud row ends in a bare LF.
  r = capture(h.session:request("TOV GET STATUS"))
  h.session:feed("TOV GET STATUS\r\n\r\n" .. RULE .. "\r\nPower\tIR\tBaud\r\nOn \tOn \t57600 \r\n\nENC     Type\r\n")
  h.session:feed(RULE .. "\r\n\r\nX4UH-CB> ")
  T.eq("a bare LF ends a line too", r.lines, {
    RULE,
    "Power\tIR\tBaud",
    "On \tOn \t57600 ",
    "",
    "ENC     Type",
    RULE,
    "",
  })
end

T.section("Another client's output while a command is in flight")
do
  -- The controller has one command line: every connection is sent the echo and
  -- the output of every other connection's commands. Once this connection has
  -- echoed a line the session typed, a reply is the output that opens with the
  -- echo of the command in flight.
  local h = newSession()
  openEchoing(h)
  local level = log:getLogLevel()
  log:setLogLevel("4 - Debug")
  local r, late
  local output = logged(function()
    r = capture(h.session:request("TOV SET DEC 003 SWITCH 002 VIDEO"))
    h.session:feed(CR_ANSWER)
    T.eq("a prompt alone is not the reply", r.lines, nil)
    h.session:feed(echoed("TOV GET DEC 002 STATUS", RULE .. "\r\n              X4UH-CB Decoder Info\r\n" .. RULE))
    T.eq("nor is a block another client asked for, in a read of its own", r.lines, nil)
    h.session:feed(echoed("TOV SET DEC 003 SWITCH 999 VIDEO", "[ERROR]Encoder 999 does not exist."))
    T.eq("nor another client's error", { r.lines, r.err }, {})
    h.session:feed(echoed("TOV SET DEC 003 SWITCH 002 VIDEO", "[SUCCESS]Set decoder 003 video from encoder 002."))
    T.eq("the output that opens with the command's echo is", r.lines, {
      "[SUCCESS]Set decoder 003 video from encoder 002.",
      "",
    })

    -- Nothing but another client's output.
    late = capture(h.session:request("TOV GET STATUS", { timeoutMs = 1000 }))
    Local.advance(600)
    h.session:feed(echoed("TOV GET DEC 002 STATUS", RULE))
    Local.advance(399)
    T.eq("output that is passed over does not give the command more time", late.err, nil)
    Local.advance(1)
  end)
  log:setLogLevel(level)
  T.eq("which times out when it would have", late.err, "Timed out waiting for the controller")
  local _, said = output:gsub("is not the reply to this driver's command", "")
  T.eq("what is in the way is said once for the connection", said, 1)
  T.contains(
    "with the start of the first that was more than a prompt",
    output,
    "('TOV GET DEC 002 STATUS " .. RULE:sub(1, 20)
  )
  T.contains("and why", output, "its command line is shared")
  local _, each = output:gsub("not the reply to '[^']+', ignored", "")
  T.eq("and each time for someone debugging", each, 4)
  T.excludes("it is not reported as output nobody asked for", output, "did not ask for")
end

T.section("Another client's output in the same read as the reply")
do
  -- As a controller sent it: two blocks another connection asked for and then
  -- the echo and reply of the command just written, the first on a connection.
  local h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  local r = capture(h.session:request("TOV FOO"))
  h.session:feed(
    echoed("TOV GET STATUS", "\r\n" .. STATUS:sub(1, -12))
      .. echoed("TOV GET DEC 003 STATUS", RULE)
      .. echoed("TOV FOO", "[ERROR]Command not found.")
  )
  T.eq("the third is the reply, though no echo had been seen before it", r.err, "Command not found.")

  -- Two that both open with the command's echo.
  h = newSession()
  openEchoing(h)
  local first = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  local second = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  local written = #h.writes
  h.session:feed(
    echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1.")
      .. echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 0.")
  )
  T.eq("the first to open with the echo is the reply", first.lines, {
    "[SUCCESS]Get GPIO 01 real input level 1.",
    "",
  })
  T.eq("what follows it was printed before the next command was written, so is not that one's", {
    #h.writes - written,
    second.lines,
  }, { 1 })
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("which gets the reply that follows its own write", second.lines, {
    "[SUCCESS]Get GPIO 01 real input level 1.",
    "",
  })

  -- What follows the reply in its read is another client's, and is said to be.
  h = newSession()
  openEchoing(h)
  local level = log:getLogLevel()
  log:setLogLevel("4 - Debug")
  local output = logged(function()
    r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
    h.session:feed(
      echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1.")
        .. echoed("TOV GET DEC 002 STATUS", RULE)
    )
  end)
  log:setLogLevel(level)
  T.eq("the reply is the reply", r.lines, { "[SUCCESS]Get GPIO 01 real input level 1.", "" })
  local _, each = output:gsub("not the reply to '[^']+', ignored", "")
  local _, said = output:gsub("is not the reply to this driver's command", "")
  T.eq("what is behind it in the read is passed over as another client's, and said to be", { each, said }, { 1, 1 })
  T.excludes("not reported as output nobody asked for", output, "did not ask for")

  -- Another client typing a command this session has already had its reply to.
  h = newSession()
  openEchoing(h)
  output = logged(function()
    r = capture(h.session:request("TOV GET STATUS"))
    h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 0."))
  end)
  T.eq("a command this session has had its reply to, typed by another client", { r.lines, r.err }, {})
  T.contains("is another client's output like any other", output, "is not the reply to this driver's command")
end

T.section("When a connection is known to echo")
do
  -- A bare CR answered CR LF and a prompt is no echo of anything typed.
  local h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  for index = 1, 50 do
    local r = capture(h.session:request("TOV GET DEC 001 STATUS"))
    h.session:feed("status " .. index .. "\r\nX4UH-CB> ")
    if not T.deepEqual(r.lines, { "status " .. index }) then
      T.eq("reply " .. index .. " with no echo in front of it", r.lines, { "status " .. index })
    end
  end
  local r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed("[SUCCESS]Get GPIO 01 real input level 1.\r\nX4UH-CB> ")
  T.eq("a server that echoes nothing is answered by the first prompt, fifty commands on", r.lines, {
    "[SUCCESS]Get GPIO 01 real input level 1.",
  })
  T.eq("with the last sixteen lines typed kept to look for an echo of", #h.session._owed, 16)
  -- The last sixteen: the echo of a line typed further back is no longer looked for.
  for index = 1, 20 do
    h.session:request("TOV GET DEC 0" .. (10 + index) .. " STATUS")
    h.session:feed("status\r\nX4UH-CB> ")
  end
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed(echoed("TOV GET DEC 012 STATUS", RULE))
  T.eq("output that opens with a line typed more than sixteen back is the first to reach a prompt, no more", r.lines, {
    "TOV GET DEC 012 STATUS",
    RULE,
    "",
  })
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed(echoed("TOV GET DEC 029 STATUS", RULE))
  T.eq("output that opens with one of the last sixteen is the echo of that line, late", { r.lines, r.err }, {})
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("and the command in flight gets the reply that opens with its own", r.lines, {
    "[SUCCESS]Get GPIO 01 real input level 1.",
    "",
  })

  -- What an earlier connection typed is not looked for on the next.
  h = newSession()
  openReady(h)
  for index = 1, 2 do
    h.session:request("TOV GET DEC 00" .. index .. " STATUS")
    h.session:feed("status\r\nX4UH-CB> ")
  end
  h.session:close("Reconnecting")
  openReady(h)
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed(echoed("TOV GET DEC 001 STATUS", RULE))
  T.eq("the echo of a line the last connection typed shows nothing about this one", r.lines, {
    "TOV GET DEC 001 STATUS",
    RULE,
    "",
  })
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed(echoed("TOV GET DEC 002 STATUS", RULE))
  T.eq("nor does the echo of the last line it typed", r.lines, { "TOV GET DEC 002 STATUS", RULE, "" })

  -- A transport that does not echo what this session types but carries what
  -- other clients type and draw. Another client asks for the status too: with
  -- no command in flight, the echo of a line this session typed shows nothing.
  h = newSession()
  openReady(h)
  local r0 = capture(h.session:request("TOV GET STATUS"))
  h.session:feed(STATUS)
  T.eq("a status with no echo in front of it", r0.lines ~= nil, true)
  h.session:feed(echoed("TOV GET STATUS", RULE))
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed("[SUCCESS]Get GPIO 01 real input level 1.\r\nX4UH-CB> ")
  T.eq("another client typing a line this session typed, with nothing in flight, changes nothing", r.lines, {
    "[SUCCESS]Get GPIO 01 real input level 1.",
  })
  -- With one in flight it is taken for the echo of that earlier line: this
  -- command then draws no reply that opens with its echo, and times out.
  h = newSession()
  openReady(h)
  h.session:request("TOV GET STATUS")
  h.session:feed(STATUS)
  local route = capture(h.session:request("TOV SET DEC 003 SWITCH 002 VIDEO", { timeoutMs = 1000 }))
  h.session:feed(echoed("TOV GET STATUS", RULE))
  h.session:feed("[SUCCESS]Set decoder 003 video from encoder 002.\r\nX4UH-CB> ")
  Local.advance(1000)
  T.eq("with a command in flight it costs that command", route.err, "Timed out waiting for the controller")
  h.session:feed("X4UH-CB> ")
  Local.advance(400)
  -- No reply has ever opened with the echo of its own command, so the timeout
  -- shows the lesson was wrong.
  for index = 1, 4 do
    r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
    h.session:feed("[SUCCESS]Get GPIO 01 real input level " .. index .. ".\r\nX4UH-CB> ")
    if not T.deepEqual(r.lines, { "[SUCCESS]Get GPIO 01 real input level " .. index .. "." }) then
      T.eq("command " .. index .. " after it", r.lines, { "[SUCCESS]Get GPIO 01 real input level " .. index .. "." })
    end
  end
  T.eq(
    "but not the connection: the commands after it are answered by their prompts again",
    { r.lines ~= nil, h.lost },
    {
      true,
      {},
    }
  )

  -- From the first reply that opens with the command.
  h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("the first echoed reply is read as before", r.lines, { "[SUCCESS]Get GPIO 01 real input level 1.", "" })
  r = capture(h.session:request("TOV GET DEC 999 STATUS"))
  h.session:feed(echoed("TOV GET STATUS", RULE))
  T.eq("and from then on output that opens with something else is passed over", { r.lines, r.err }, {})
  h.session:feed(echoed("TOV GET DEC 999 STATUS", "[ERROR]Decoder 999 does not exist."))
  T.eq("for the reply", r.err, "Decoder 999 does not exist.")

  -- From the echo of the command before, where the first reply was another client's.
  h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  local wrong = capture(h.session:request("TOV SET DEC 003 SWITCH 999 VIDEO"))
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed(echoed("TOV GET STATUS", RULE))
  T.eq("before any echo has been seen, the first output to reach a prompt is the reply", wrong.lines, {
    "TOV GET STATUS",
    RULE,
    "",
  })
  h.session:feed(echoed("TOV SET DEC 003 SWITCH 999 VIDEO", "[ERROR]Encoder 999 does not exist."))
  T.eq("the reply that was owed is not taken for the next command's", { r.lines, r.err }, {})
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("which gets its own", r.lines, { "[SUCCESS]Get GPIO 01 real input level 1.", "" })

  -- Two replies behind: two blocks other clients asked for, each ending a read
  -- of its own, before the first reply on a connection, with commands queued.
  h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  local commands = {
    "TOV SET DEC 003 SENDGUEST HEX 6B 61 20 30 31 20 66 66 0D",
    "TOV SET DEC 003 SWITCH 002 RS232",
    "TOV SET DEC 003 SWITCH 002 VIDEO",
    "TOV SET DEC 003 SWITCH 999 VIDEO",
  }
  local replies = {
    "[SUCCESS]Set decoder 003 serial guest message success.",
    "[ERROR]Decoder 003 can not change source in guest mode.",
    "[SUCCESS]Set decoder 003 video from encoder 002.",
    "[ERROR]Encoder 999 does not exist.",
  }
  local results = {}
  for index, command in ipairs(commands) do
    results[index] = capture(h.session:request(command))
  end
  output = logged(function()
    h.session:feed(echoed("TOV GET STATUS", RULE))
    h.session:feed(echoed("TOV GET DEC 002 STATUS", RULE))
    for index, command in ipairs(commands) do
      h.session:feed(echoed(command, replies[index]))
    end
  end)
  T.eq("before any echo has been seen, the first two commands take what reaches a prompt first", {
    results[1].lines and results[1].lines[1],
    results[2].lines and results[2].lines[1],
  }, { "TOV GET STATUS", "TOV GET DEC 002 STATUS" })
  T.eq(
    "the reply to the first, two commands late, shows the connection echoes: the third gets its own",
    results[3].lines,
    {
      "[SUCCESS]Set decoder 003 video from encoder 002.",
      "",
    }
  )
  T.eq("and the fourth is refused in its own reply's words", results[4].err, "Encoder 999 does not exist.")
  local _, mispaired = output:gsub("arrived after other output had been taken for it", "")
  T.eq("each reply that came after its command had been given something else is reported", mispaired, 2)
  T.contains(
    "by the command, a route the controller refused among them",
    output,
    "The controller's reply to 'TOV SET DEC 003 SWITCH 002 RS232' arrived after other output had been taken for it"
  )
  T.excludes("and not as another client's output", output, "is not the reply to this driver's command")
  -- Each of those replies is looked for once: the same line typed again later
  -- is another client typing it.
  output = logged(function()
    r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
    h.session:feed(echoed(commands[2], replies[2]))
    h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  end)
  _, mispaired = output:gsub("arrived after other output had been taken for it", "")
  T.eq("a line whose reply has been seen, typed again by another client, is not that reply once more", {
    mispaired,
    r.lines,
  }, { 0, { "[SUCCESS]Get GPIO 01 real input level 1.", "" } })
  T.contains("but another client's output", output, "is not the reply to this driver's command")

  -- Nothing of it carries over to the next connection.
  h = newSession()
  openEchoing(h)
  local output = logged(function()
    h.session:request("TOV GET STATUS")
    h.session:feed(echoed("TOV GET DEC 002 STATUS", RULE))
  end)
  T.contains("another client's output is said to be in the way", output, "is not the reply to this driver's command")
  h.session:close("Reconnecting")
  openReady(h)
  -- What the last connection typed, echoed on this one before it has typed anything.
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", RULE))
  h.session:feed(echoed("TOV GET STATUS", RULE))
  r = capture(h.session:request("TOV GET DEC 001 STATUS"))
  h.session:feed("status\r\nX4UH-CB> ")
  T.eq("a new connection has not been seen to echo, whatever the last one typed", r.lines, { "status" })
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  output = logged(function()
    h.session:request("TOV GET STATUS")
    h.session:feed(echoed("TOV GET DEC 002 STATUS", RULE))
  end)
  T.contains("and says again what is in the way", output, "is not the reply to this driver's command")
end

T.section("What an echo looks like")
do
  local h = newSession()
  openEchoing(h)
  -- A byte at a time.
  local r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  local text = echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1.")
  for index = 1, #text do
    h.session:feed(text:sub(index, index))
  end
  T.eq("a byte at a time", r.lines, { "[SUCCESS]Get GPIO 01 real input level 1.", "" })

  -- A CR LF cut in two, behind another client's output in the same read.
  r = capture(h.session:request("TOV GET GPIO 1 STATUS"))
  h.session:feed(echoed("TOV GET STATUS", RULE) .. "TOV GET GPIO 1 STATUS\r\n\r\n" .. RULE .. "\r")
  h.session:feed("\nGPIO   DIR    Set   Get\r")
  h.session:feed("\n01     In     -     1\r\n" .. RULE .. "\r\n\r\nX4UH-CB> ")
  T.eq("a CR LF cut in two is one line end", r.lines, {
    RULE,
    "GPIO   DIR    Set   Get",
    "01     In     -     1",
    RULE,
    "",
  })

  -- What another client had half typed is on the echo's line, in front of it.
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed("TOV GE")
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("with another client's keystrokes in front of it on the line", r.lines, {
    "[SUCCESS]Get GPIO 01 real input level 1.",
    "",
  })

  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed("\r\nTOV GE" .. echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("and an empty line above that", r.lines, { "[SUCCESS]Get GPIO 01 real input level 1.", "" })

  -- A prompt that trailed another client's block, on the echo's line.
  r = capture(h.session:request("TOV FOO"))
  h.session:feed("X4UH-CB> TOV FOO\r\n[ERROR]Command not found.\r\n\r\nX4UH-CB> ")
  T.eq("with a prompt in front of it on the line", r.err, "Command not found.")

  -- A command of spaces has no echo to look for.
  r = capture(h.session:request("   "))
  h.session:feed("   \r\nX4UH-CB> ")
  T.eq("a blank command is answered by the next prompt", r.lines, {})

  -- A command that starts like a prompt, as one pasted with the prompt it was
  -- copied behind does: its echo is not the end of anything.
  for _, typed in ipairs({ "X4UH-CB> TOV GET STATUS", "A>B", "PROMPT> X", "X4UH-CB>" }) do
    r = capture(h.session:request(typed))
    h.session:feed(echoed(typed, "[ERROR]Command not found."))
    T.eq("'" .. typed .. "' gets its reply, its echo ending nothing", r.err, "Command not found.")
  end
  r = capture(h.session:request("X4UH-CB> TOV GET STATUS"))
  text = echoed("X4UH-CB> TOV GET STATUS", "[ERROR]Command not found.")
  for index = 1, #text do
    h.session:feed(text:sub(index, index))
  end
  T.eq("such an echo a byte at a time", r.err, "Command not found.")
  r = capture(h.session:request("A>B"))
  h.session:feed(echoed("TOV GET DEC 002 STATUS", RULE):sub(1, -10))
  T.eq("another client's block, its prompt still to come", { r.lines, r.err }, {})
  h.session:feed("X4UH-CB> A>B\r\n[ERROR]Command not found.\r\n\r\nX4UH-CB> ")
  T.eq("such an echo behind the prompt that ends another client's block", r.err, "Command not found.")
  r = capture(h.session:request("X4UH-CB> TOV GET STATUS"))
  h.session:feed(CR_ANSWER)
  T.eq("a prompt alone ahead of such an echo is not its reply", { r.lines, r.err }, {})
  h.session:feed(echoed("X4UH-CB> TOV GET STATUS", "[ERROR]Command not found."))
  T.eq("nor in the way of it", { r.err, h.session:isReady(), h.lost }, { "Command not found.", true, {} })

  -- Two commands that start alike: IR codes for one endpoint share more than
  -- their first 48 characters.
  local ours = "TOV SET DEC 001 IR SEND 0000 006D 0022 0002 0155 00AB 0015 0040 0015 0015"
  local theirs = "TOV SET DEC 001 IR SEND 0000 006D 0022 0002 0155 00AB 0015 0015 0015 0040"
  r = capture(h.session:request(ours))
  h.session:feed(echoed(theirs, "[ERROR]Decoder 001 does not exist."))
  T.eq("another command that starts as this one does is not this one", { r.lines, r.err }, {})
  h.session:feed(echoed(ours, "[SUCCESS]Set decoder 001 IR data success."))
  T.eq("which gets its own reply", r.lines, { "[SUCCESS]Set decoder 001 IR data success.", "" })
  r = capture(h.session:request(ours))
  h.session:feed(ours:sub(1, 56) .. "\r\n[SUCCESS]Set decoder 001 IR data success.\r\n\r\nX4UH-CB> ")
  T.eq("an echo that was cut short is still the echo", r.lines, { "[SUCCESS]Set decoder 001 IR data success.", "" })

  -- A longer command that starts with all of this one is another command too.
  r = capture(h.session:request(ours))
  h.session:feed(echoed(ours .. " 0015", "[ERROR]Decoder 001 does not exist."))
  T.eq("a longer command that starts with all of this one is not this one", { r.lines, r.err }, {})
  h.session:feed(echoed(ours, "[SUCCESS]Set decoder 001 IR data success."))
  T.eq("which gets its own reply again", r.lines, { "[SUCCESS]Set decoder 001 IR data success.", "" })

  -- A shorter one that this one starts with is another command where it is
  -- shorter than an echo is taken to be cut to.
  local status = "TOV GET DEC 003 STATUS"
  r = capture(h.session:request(status .. " X"))
  h.session:feed(echoed(status, RULE))
  T.eq("a shorter command of 22 characters that this one starts with is not this one", { r.lines, r.err }, {})
  h.session:feed(echoed(status .. " X", "[ERROR]Unknown parameter."))
  T.eq("which is refused in its own words", r.err, "Unknown parameter.")

  -- From 48 characters on it is what this one's echo would be, cut short. The
  -- two cannot be told apart, and its output is taken for the reply.
  local serial = "TOV SET DEC 003 SENDGUEST HEX 6B 61 20 30 31 20 66 66 0D"
  r = capture(h.session:request(serial .. " 0A"))
  h.session:feed(echoed(serial, "[ERROR]Decoder 003 does not exist."))
  T.eq("a shorter command of 56 characters that this one starts with is taken for its echo", {
    #serial,
    r.err,
  }, { 56, "Decoder 003 does not exist." })
  local output = logged(function()
    h.session:feed(echoed(serial .. " 0A", "[SUCCESS]Set decoder 003 serial guest message success."))
  end)
  T.contains(
    "and this one's own reply, when it comes, is reported as output nobody asked for",
    output,
    "did not ask for"
  )
  r = capture(h.session:request(serial))
  h.session:feed(echoed(serial .. " 0A", "[ERROR]Decoder 003 does not exist."))
  T.eq("the longer one is not taken for the shorter one's", { r.lines, r.err }, {})
  h.session:feed(echoed(serial, "[SUCCESS]Set decoder 003 serial guest message success."))
  T.eq("which gets its own reply", r.lines, { "[SUCCESS]Set decoder 003 serial guest message success.", "" })

  -- Unless the shorter one is this session's own, typed earlier and still owed
  -- its echo: then its reply, late, is known for what it is.
  h = newSession()
  openEchoing(h)
  local late = capture(h.session:request(serial, { timeoutMs = 1000 }))
  Local.advance(1000)
  T.eq("the shorter command times out, its echo not having come back", late.err, "Timed out waiting for the controller")
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  r = capture(h.session:request(serial .. " 0A"))
  output = logged(function()
    h.session:feed(echoed(serial, "[ERROR]Decoder 003 does not exist."))
  end)
  T.eq("its reply, arriving while the longer one is in flight, is not taken for the longer one's", {
    r.lines,
    r.err,
  }, {})
  T.excludes("nor put down to another client", output, "Another Telnet")
  h.session:feed(echoed(serial .. " 0A", "[SUCCESS]Set decoder 003 serial guest message success."))
  T.eq("which gets its own", r.lines, { "[SUCCESS]Set decoder 003 serial guest message success.", "" })
  -- Once, for the one that is owed: the next line like it is as before.
  r = capture(h.session:request(serial .. " 0A"))
  h.session:feed(echoed(serial, "[ERROR]Decoder 003 does not exist."))
  T.eq("another client typing the shorter one afterwards is taken for the echo cut short, as before", {
    r.lines,
    r.err,
  }, { nil, "Decoder 003 does not exist." })

  -- Two earlier ones, each the start of the next, both late: each reply is
  -- known for the line it is the whole of.
  h = newSession()
  openEchoing(h)
  for _, earlier in ipairs({ serial, serial .. " 0A" }) do
    h.session:request(earlier, { timeoutMs = 1000 })
    Local.advance(1000)
    h.session:feed(CR_ANSWER)
    Local.advance(400)
  end
  r = capture(h.session:request(serial .. " 0A 0D"))
  h.session:feed(echoed(serial, "[ERROR]Decoder 003 does not exist."))
  h.session:feed(echoed(serial .. " 0A", "[ERROR]Decoder 003 does not exist."))
  T.eq("the late replies to two earlier commands that this one starts with are passed over", { r.lines, r.err }, {})
  h.session:feed(echoed(serial .. " 0A 0D", "[SUCCESS]Set decoder 003 serial guest message success."))
  T.eq("and it gets its own", r.lines, { "[SUCCESS]Set decoder 003 serial guest message success.", "" })

  -- Space typed around a command is not part of the line that is looked for.
  h = newSession()
  openEchoing(h)
  h.session:request(" " .. serial .. " ", { timeoutMs = 1000 })
  Local.advance(1000)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  r = capture(h.session:request(serial .. " 0A"))
  h.session:feed(echoed(" " .. serial .. " ", "[ERROR]Decoder 003 does not exist."))
  T.eq("the late reply to an earlier command typed with space around it is passed over too", { r.lines, r.err }, {})
  h.session:feed(echoed(serial .. " 0A", "[SUCCESS]Set decoder 003 serial guest message success."))
  T.eq("and the one in flight gets its own", r.lines, {
    "[SUCCESS]Set decoder 003 serial guest message success.",
    "",
  })
  h = newSession()
  openEchoing(h)
  h.session:request(serial, { timeoutMs = 1000 })
  Local.advance(1000)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  r = capture(h.session:request(serial .. " "))
  h.session:feed(echoed(serial .. " ", "[SUCCESS]Set decoder 003 serial guest message success."))
  T.eq("the same command typed again with a space behind it is no longer than the earlier one", r.lines, {
    "[SUCCESS]Set decoder 003 serial guest message success.",
    "",
  })

  -- The same command again is not an earlier line: its echo is its own.
  h = newSession()
  openEchoing(h)
  late = capture(h.session:request(serial, { timeoutMs = 1000 }))
  Local.advance(1000)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  r = capture(h.session:request(serial))
  h.session:feed(echoed(serial, "[SUCCESS]Set decoder 003 serial guest message success."))
  T.eq("a command typed again after it timed out is answered by the next reply that opens with it", {
    late.err,
    r.lines,
  }, { "Timed out waiting for the controller", { "[SUCCESS]Set decoder 003 serial guest message success.", "" } })

  -- A line that is no shorter than the one in flight is not looked for among
  -- the earlier ones: with another client's keystrokes in front it is the echo.
  h = newSession()
  openEchoing(h)
  late = capture(h.session:request("XXTOV GET GPIO 1 LEVEL", { timeoutMs = 1000 }))
  Local.advance(1000)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed("XX" .. echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("an echo behind keystrokes that make the line an earlier command is still the echo", r.lines, {
    "[SUCCESS]Get GPIO 01 real input level 1.",
    "",
  })
end

T.section("A command that starts like a prompt, where nothing has been seen to echo")
do
  -- The first command on a connection.
  local h = newSession()
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  local r = capture(h.session:request("X4UH-CB> TOV GET STATUS"))
  h.session:feed(echoed("X4UH-CB> TOV GET STATUS", "[ERROR]Command not found."))
  T.eq("echoed: it gets its reply", r.err, "Command not found.")
  -- On a transport that echoes nothing.
  h = newSession()
  openReady(h)
  r = capture(h.session:request("X4UH-CB> TOV GET STATUS"))
  h.session:feed("[ERROR]Command not found.\r\nX4UH-CB> ")
  T.eq("not echoed: the prompt that ends its reply is not taken for the start of its echo", r.err, "Command not found.")
end

T.section("A timeout on a connection that echoes")
do
  local h = newSession()
  openEchoing(h)
  local first = capture(h.session:request("TOV GET STATUS", { timeoutMs = 1000 }))
  local second = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  Local.advance(1100)
  T.eq("is followed by a resync", { first.err, h.writes[#h.writes] }, { "Timed out waiting for the controller", "\r" })
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  T.eq("whose prompt is still the CR's answer", h.writes[#h.writes], "TOV GET GPIO 1 LEVEL\r")
  -- The reply that timed out turns up now.
  h.session:feed(echoed("TOV GET STATUS", RULE))
  T.eq("a reply that comes late is not the next command's", { second.lines, second.err }, {})
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("which gets its own", second.lines, { "[SUCCESS]Get GPIO 01 real input level 1.", "" })

  -- A reply that is only late was given to nobody else.
  h = newSession()
  openEchoing(h)
  h.session:request("TOV GET STATUS", { timeoutMs = 1000 })
  second = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  Local.advance(1100)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  local output = logged(function()
    h.session:feed(echoed("TOV GET STATUS", RULE))
  end)
  T.eq("the late reply to a command that timed out is passed over", { second.lines, second.err }, {})
  T.excludes("without being reported as given to another command", output, "arrived after other output")
  T.excludes("or as another client's output", output, "is not the reply to this driver's command")

  -- What the connection has shown is not forgotten over the resync: output that
  -- opens with neither the command nor the one before it is still passed over.
  h = newSession()
  openEchoing(h)
  h.session:request("TOV GET STATUS", { timeoutMs = 1000 })
  local route = capture(h.session:request("TOV SET DEC 003 SWITCH 999 VIDEO"))
  Local.advance(1100)
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  T.eq("after the resync the next command goes out", h.writes[#h.writes], "TOV SET DEC 003 SWITCH 999 VIDEO\r")
  h.session:feed(echoed("TOV GET DEC 002 STATUS", "[SUCCESS]someone else's"))
  T.eq("another client's output is still not its reply", { route.lines, route.err }, {})
  h.session:feed(echoed("TOV SET DEC 003 SWITCH 999 VIDEO", "[ERROR]Encoder 999 does not exist."))
  T.eq("and a route the controller refused is reported refused", route.err, "Encoder 999 does not exist.")
end

T.section("A waiter that closes or reopens a session that echoes")
do
  local h = newSession()
  openEchoing(h)
  local written = #h.writes
  h.session:request("TOV GET GPIO 1 LEVEL"):next(function()
    h.session:close("Stopped")
  end)
  local queued = capture(h.session:request("TOV GET STATUS"))
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1.") .. "TOV GE")
  T.eq("closing: what was queued fails and is not written", { queued.err, #h.writes - written }, { "Stopped", 1 })
  Local.advance(20 * 1000)
  T.eq("and nothing is reported lost", h.lost, {})

  h = newSession()
  openEchoing(h)
  h.session:request("TOV GET GPIO 1 LEVEL"):next(function()
    h.session:close("Reconnecting")
    h.session:open()
  end)
  written = #h.writes
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1.") .. "TOV GE")
  Local.advance(300)
  T.eq("reopening: the new sync starts once", { #h.writes - written, h.writes[#h.writes] }, { 1, "\r" })
  h.session:feed(CR_ANSWER)
  Local.advance(400)
  T.eq("and completes", h.session:isReady(), true)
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
  local opened = Local.now()
  h.session:open()
  Local.advance(87499)
  T.eq("never ready", h.ready, 0)
  T.eq("not lost before the third attempt has run out", h.lost, {})
  T.eq(
    "two rounds, a CR, EXITGUEST, the CR that ends its line, and the CR and status request again",
    timed(h, opened),
    {
      { 300, "\r" },
      { 5600, "TOV GET STATUS\r" },
      { 25600, "\r" },
      { 30900, "TOV GET STATUS\r" },
      { 50900, "\r" },
      { 56200, "EXITGUEST" },
      { 57200, "\r" },
      { 62200, "\r" },
      { 67500, "TOV GET STATUS\r" },
    }
  )
  local output = logged(function()
    Local.advance(1)
  end)
  T.eq("then reported as not answering", h.lost, { NOT_ANSWERING })
  T.contains("with what it had sent", output, "having sent nothing")
end

T.section("A command line that stops executing")
do
  -- Something put it in guest mode: commands time out and a CR draws nothing.
  -- A connection whose CR has been answered is never sent EXITGUEST, for the
  -- command line may be back at its prompt by the time it arrives. The session
  -- gives the connection up instead, and the next one is greeted.
  local h = newSession()
  openReady(h)
  local asked = Local.now()
  h.session:request("TOV GET STATUS", { timeoutMs = 1000 })
  local second = capture(h.session:request("TOV SET DEC 001 OUTPUT ON"))
  local written = #h.writes
  Local.advance(1000 + 3 * ROUND - 1)
  T.eq("the resync is three rounds of CR and status request, with no EXITGUEST", timed(h, asked + 1000, written + 1), {
    { 0, "\r" },
    { CR_WAIT, "TOV GET STATUS\r" },
    { ROUND, "\r" },
    { ROUND + CR_WAIT, "TOV GET STATUS\r" },
    { 2 * ROUND, "\r" },
    { 2 * ROUND + CR_WAIT, "TOV GET STATUS\r" },
  })
  T.eq("the connection is kept until the third has run out", h.lost, {})
  Local.advance(1)
  T.eq("then given up, 75.9 s after the command timed out", h.lost, { NOT_ANSWERING })
  T.eq("and what was waiting fails with it", second.err, NOT_ANSWERING)
  openGreeted(h)
  Local.advance(1)
  T.eq("the next connection is sent EXITGUEST on its first unanswered CR", h.writes[#h.writes], "EXITGUEST")
  h.session:feed(EXITED_BARE)
  h.session:feed(CR_ANSWER)
  Local.advance(300)
  T.eq("and is ready on the verdict and a prompt", h.ready, 2)
  local third = capture(h.session:request("TOV SET DEC 001 OUTPUT ON"))
  T.eq("commands go out again", h.writes[#h.writes], "TOV SET DEC 001 OUTPUT ON\r")
  h.session:feed("[SUCCESS]ok\r\nX4UH-CB> ")
  T.eq("and are answered", third.lines, { "[SUCCESS]ok" })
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

  -- On a connection that echoes, where each block another client asked for is
  -- told from the next.
  h = newSession()
  openEchoing(h)
  T.eq(
    "a stray prompt on a connection that echoes is not worth one either",
    warnings(function()
      h.session:feed(CR_ANSWER)
    end),
    0
  )
  T.eq(
    "and output there is reported once as well",
    warnings(function()
      h.session:feed(echoed("TOV GET STATUS", RULE) .. echoed("TOV GET DEC 002 STATUS", RULE))
      h.session:feed(echoed("TOV FOO", "[ERROR]Command not found."))
    end),
    1
  )
  r = capture(h.session:request("TOV GET GPIO 1 LEVEL"))
  h.session:feed(echoed("TOV GET GPIO 1 LEVEL", "[SUCCESS]Get GPIO 01 real input level 1."))
  T.eq("and commands carry on", r.lines, { "[SUCCESS]Get GPIO 01 real input level 1.", "" })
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

  -- On a connection that echoes, with another client on the command line.
  local question = 'Sure to RESET system to default settings? Type "Yes" after next prompt to confirm...'
  h = newSession()
  openEchoing(h)
  r = capture(h.session:request("TOV SET RESET"))
  h.session:feed(echoed("TOV SET RESET", question))
  T.eq("echoed: answered No", h.writes[#h.writes], "No\r")
  h.session:feed(echoed("TOV GET DEC 002 STATUS", RULE))
  T.eq("echoed: another client's block is not the cancel", { r.lines, r.err }, {})
  h.session:feed(echoed("No", "[SUCCESS]RESET process ignored."))
  T.eq("echoed: the cancel is, without the echo of the No", r.lines, { "[SUCCESS]RESET process ignored.", "" })

  -- What another client had half typed when the question came was received
  -- before the No was written, so it is no part of the No's echo.
  r = capture(h.session:request("TOV SET RESET"))
  h.session:feed(echoed("TOV SET RESET", question) .. "TOV GE")
  T.eq("echoed: answered No again", h.writes[#h.writes], "No\r")
  h.session:feed(echoed("No", "[SUCCESS]RESET process ignored."))
  T.eq("echoed: what came before the No does not hide its echo", r.lines, {
    "[SUCCESS]RESET process ignored.",
    "",
  })

  -- Each of the three questions as the emulator words them, which is as the API
  -- reference does, with its empty line before the prompt. A controller echoes
  -- what is typed, the session's No as well; the reply is pinned line for line
  -- where nothing is echoed.
  for _, echo in ipairs({ false, true }) do
    local case = echo and "echoed: " or ""
    local emu = Fixtures.emulator({ banner = "prompt", echo = echo })
    local session = Session:new({
      name = echo and "Echoing" or "Emulated",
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
    T.truthy(case .. "a session on the emulator is ready", session:isReady())
    for _, command in ipairs({ "TOV SET RESET", "TOV SET RESET NETWORK", "TOV SET RESET ALL" }) do
      r = capture(session:request(command))
      Local.advance(100)
      T.eq(case .. command .. " is answered No", emu.log[#emu.log], "No")
      if echo then
        T.contains(
          case .. command .. " completes with the cancel",
          table.concat(r.lines or {}, "\n"),
          "[SUCCESS]RESET process ignored."
        )
      else
        T.eq(command .. " completes with the cancel", r.lines, { "[SUCCESS]RESET process ignored.", "" })
      end
    end
    T.falsy(case .. "and no question is left open", emu.console.pendingReset)
  end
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

T.section("A full queue")
do
  local h = newSession()
  openReady(h)
  capture(h.session:request("TOV GET STATUS"))
  local first = capture(h.session:request("TOV GET DEC 001 STATUS", { priority = Session.Priority.LOW }))
  local second = capture(h.session:request("TOV GET DEC 002 STATUS", { priority = Session.Priority.LOW }))
  local function high()
    return capture(h.session:request("TOV SET DEC 001 OUTPUT ON", { priority = Session.Priority.HIGH }))
  end
  for _ = 1, 254 do
    high()
  end
  T.eq("drops nothing while there is room", { first.err, second.err }, {})
  high()
  T.eq("then the oldest of the lowest priority", { first.err, second.err }, { Session.QUEUE_FULL })
  high()
  T.eq("and the next", second.err, Session.QUEUE_FULL)
  T.eq("and with none left refuses the newest", high().err, Session.QUEUE_FULL)
end

T.section("A coalesced request runs after what was queued before it")
do
  -- Keys can overlap: a route for every decoder must not overwrite a newer one for decoder 1.
  local h = newSession()
  openReady(h)
  capture(h.session:request("TOV GET STATUS"))
  local high = Session.Priority.HIGH
  capture(h.session:request("TOV SET DEC 001 SWITCH 001 VIDEO", { priority = high, key = "Route:1:VIDEO" }))
  capture(h.session:request("TOV SET DEC 000 SWITCH 002 VIDEO", { priority = high, key = "Route:0:VIDEO" }))
  capture(h.session:request("TOV SET DEC 001 SWITCH 003 VIDEO", { priority = high, key = "Route:1:VIDEO" }))
  h.session:feed("status\r\nX4UH-CB> ")
  T.eq("the route for every decoder goes first", h.writes[#h.writes], "TOV SET DEC 000 SWITCH 002 VIDEO\r")
  h.session:feed("[SUCCESS]Set decoder 000 video from encoder 002.\r\nX4UH-CB> ")
  T.eq("then decoder 1's newest route", h.writes[#h.writes], "TOV SET DEC 001 SWITCH 003 VIDEO\r")
end

T.section("A write that raises ends the session")
do
  local h = newSession()
  openReady(h)
  h.session._write = function()
    error("socket gone")
  end
  local command = capture(h.session:request("TOV GET STATUS"))
  T.eq("and the command with it", { command.err, h.session:isOpen() }, { "Write failed", false })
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
