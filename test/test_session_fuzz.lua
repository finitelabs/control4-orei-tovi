-- Random traffic against the command session, with what must hold checked as it
-- goes. The runs are seeded, so a failure repeats.
--
-- First the session alone, fed random streams in random pieces: its own replies,
-- other clients' blocks, prompts alone, verdicts with no prompt, junk, lines
-- half typed, long listings, a greeting on time, late, cut in two by a pause, or
-- not at all, closes and reopens. Its commands include two that share their
-- first 53 characters, one that is the start of another, and one that starts
-- like a prompt. Then connections that are greeted and silent, over and over,
-- with EXITGUEST answered and the connection ended every way. Then the whole
-- connection (Controller, Telnet transport and session) against the emulator
-- with its options drawn at random, and a second client that types commands,
-- enters guest mode and leaves it. Last, the session's own exchanges in guest
-- mode on such controllers, with a device on the port that echoes what it is
-- sent.
--
-- What must hold:
--   * EXITGUEST is written at most once on a connection, and as that token alone;
--   * never on a connection the session has been ready on;
--   * never once a prompt has arrived behind the session's first write, but for
--     the prompt that ends a greeting arriving on its own;
--   * with a controller that closes the connection on it at a normal prompt, not
--     twice at a normal prompt within ten minutes unless both followed two rounds
--     of CR and status request that drew nothing;
--   * on one unanswered CR, not twice within ten minutes unless the connection
--     the first went out on was sent a verdict and then answered a command with
--     that command's own reply;
--   * on one unanswered CR, never within ten minutes of a connection that closed
--     on it, nor of one written while it was ruled out, whatever the connections
--     since have answered; and always where nothing rules it out;
--   * on a connection that had been seen to echo, no reply is another command's
--     output, however alike the two commands start, with one exception: another
--     client's command that is shorter than the one in flight, 48 characters or
--     more, and all of it the start of the one in flight. That is what the echo
--     of the one in flight would be if it were cut short, so its output is taken
--     for the reply. Whether a connection had been seen to echo is the test's own
--     reckoning, not the session's: a reply has been delivered on it that
--     opened with the echo of its command. For the session alone that is a
--     reply exactly its command's own, which only such output can be; for the
--     whole connection, one for which the first thing the controller said after
--     the command was written was the command;
--   * every request is settled exactly once, and so is every exchange;
--   * an exchange's EXITGUEST is that token alone;
--   * a command does not wait through two stays in guest mode begun after it
--     was queued, whatever its priority and however often exchanges are made;
--   * on a connection that echoes, what an exchange hands its receiver is
--     never a reply to one of this session's own commands, nor the command
--     line's prompt behind one. Where nothing is echoed the session cannot pair
--     replies with commands at all once another client is typing;
--   * a run ends ready or closed, with nothing left waiting.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_session_fuzz.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local
local Session = require("tovi.session")
local Controller = require("tovi.controller")

local RULE = string.rep("=", 64)
local PROMPT = "X4UH-CB> "
local TITLE = "Welcome To X4UH-CB Terminal Control System"
local BANNER = "\r\n"
  .. RULE
  .. "\r\n"
  .. TITLE
  .. "\r\nFW Version: 1.10.03\r\n"
  .. 'Type "HELP" For More Information\r\n'
  .. RULE
  .. "\r\n"
  .. PROMPT
local TEN_MINUTES = 10 * 60 * 1000

--- A generator of the same numbers on every platform. Its products stay below
--- 2^53, where a double still holds every integer: one that does not falls into
--- a cycle of a few thousand numbers, and the runs repeat.
--- @param seed integer The seed.
--- @return fun(n: integer): integer random Returns 1 to n.
local function generator(seed)
  local state = seed % 2147483646 + 1
  return function(n)
    state = (state * 16807) % 2147483647
    return state % n + 1
  end
end

--- Whether what a controller sent opens with a line, behind nothing but empty
--- lines and prompts.
--- @param text string What it sent.
--- @param line string The line.
--- @return boolean opens True if it does.
local function opensWith(text, line)
  for said in (text:gsub("\r\n", "\n"):gsub("\r", "\n") .. "\n"):gmatch("(.-)\n") do
    said = said:gsub("^%s+", "")
    while said:match("^[%w%-]+>") do
      said = said:gsub("^[%w%-]+>%s*", "", 1)
    end
    if said ~= "" then
      return said:gsub("%s+$", "") == line
    end
  end
  return false
end

--- Collects what did not hold, each kind once with how often it happened.
local function collector()
  local found = { list = {}, count = {} }
  function found.add(run, what)
    if not found.count[what] then
      found.list[#found.list + 1] = what .. " (first in run " .. run .. ")"
    end
    found.count[what] = (found.count[what] or 0) + 1
  end
  return found
end

T.section("The session alone, on random streams")
do
  local IR_ONE = "TOV SET DEC 001 IR SEND 0000 006D 0022 0002 0155 00AB 0015 0040 0015 0015"
  local IR_OTHER = "TOV SET DEC 001 IR SEND 0000 006D 0022 0002 0155 00AB 0015 0015 0015 0040"
  local SERIAL = "TOV SET DEC 003 SENDGUEST HEX 6B 61 20 30 31 20 66 66 0D"
  local STATUS = "TOV GET DEC 003 STATUS"
  local COMMANDS = {
    "TOV GET STATUS",
    "TOV GET GPIO 1 LEVEL",
    "TOV SET DEC 003 SWITCH 002 VIDEO",
    STATUS,
    STATUS .. " X",
    "FOO",
    IR_ONE,
    IR_OTHER,
    SERIAL,
    SERIAL .. " 0A",
    "A>B",
  }
  -- Commands that start alike: two of one length that share their first 53
  -- characters, one of 56 that a longer one starts with, and one of 22 that a
  -- longer one starts with.
  local ALIKE = {
    [IR_ONE] = IR_OTHER,
    [IR_OTHER] = IR_ONE,
    [SERIAL] = SERIAL .. " 0A",
    [SERIAL .. " 0A"] = SERIAL,
    [STATUS] = STATUS .. " X",
    [STATUS .. " X"] = STATUS,
  }
  local RUNS = 300
  local random = generator(7)
  local found = collector()
  local tokens, early, delivered, echoed, failed, connections = 0, 0, 0, 0, 0, 0
  local lifted, split, alike, cutAlike = 0, 0, 0, 0

  for run = 1, RUNS do
    local conn
    local requests, inFlight, typed = {}, nil, 0
    local lastEarly = nil
    local session
    session = Session:new({
      name = "Fuzz" .. run,
      write = function(data)
        if data:find("EXITGUEST", 1, true) then
          conn.tokens = conn.tokens + 1
          tokens = tokens + 1
          if Local.now() - conn.opened < 50 * 1000 then
            early = early + 1
            if lastEarly and Local.now() - lastEarly.at < TEN_MINUTES then
              if lastEarly.conn.borneOut then
                lifted = lifted + 1
              else
                found.add(run, "EXITGUEST on one unanswered CR twice within ten minutes, the first not borne out")
              end
            end
            lastEarly = { at = Local.now(), conn = conn }
          end
          if data ~= "EXITGUEST" then
            found.add(run, "EXITGUEST written with something else")
          end
          if conn.tokens > 1 then
            found.add(run, "EXITGUEST written twice on one connection")
          end
          if conn.ready then
            found.add(run, "EXITGUEST on a connection the session had been ready on")
          end
          if conn.prompted then
            found.add(run, "EXITGUEST after a prompt had arrived behind the session's first write")
          end
        elseif data ~= "\r" then
          inFlight = data:sub(1, -2)
          typed = typed + 1
        end
        conn.wrote = true
      end,
      onReady = function()
        conn.ready = true
      end,
    })

    local function request()
      local command = COMMANDS[random(#COMMANDS)]
      local record = { command = command, settled = 0 }
      requests[#requests + 1] = record
      local written = typed
      session:request(command, { timeoutMs = 500 + random(4000) }):next(function(lines)
        record.settled = record.settled + 1
        record.lines = lines
        record.echoing = conn.echoing
        delivered = delivered + 1
        echoed = echoed + (conn.echoing and 1 or 0)
        if #lines == 2 and lines[1] == "[SUCCESS]own " .. command and lines[2] == "" then
          conn.echoing = true
          conn.borneOut = conn.verdict
        end
      end, function()
        record.settled = record.settled + 1
      end)
      local other = ALIKE[command]
      if other and typed > written and random(2) == 1 then
        -- Another client's command that starts as this one does, answered
        -- before this one is.
        alike = alike + 1
        session:feed(other .. "\r\n[SUCCESS]other " .. other .. "\r\n\r\n" .. PROMPT)
        conn.prompted = true
      end
    end

    --- One thing a controller might send, and whether it ends in a prompt.
    local function output()
      local kind = random(14)
      if kind == 1 or (kind >= 13 and not session:isReady()) then
        return "\r\n" .. PROMPT, true
      elseif (kind == 2 or kind >= 9) and inFlight then
        return inFlight .. "\r\n[SUCCESS]own " .. inFlight .. "\r\n\r\n" .. PROMPT, true
      elseif kind == 3 then
        local other = COMMANDS[random(#COMMANDS)]
        return other .. "\r\n[SUCCESS]other " .. other .. "\r\n\r\n" .. PROMPT, true
      elseif kind == 4 then
        return "\r\n[SUCCESS]Exit guest.\r\n", false
      elseif kind == 5 then
        return "junk " .. random(99) .. "\r\n", false
      elseif kind == 6 then
        local listing = string.rep("TOV SET DEC [dec] OUTPUT ON/OFF : text.\r\n", random(20))
        return "HELP\r\n" .. listing .. "\r\n" .. PROMPT, true
      elseif kind == 7 then
        return "EXITGUEST", false
      elseif kind == 8 then
        return ("TOV GET STATUS"):sub(1, random(10)), false
      end
      local block = "\r\n" .. RULE .. "\r\nENC     Type\r\n001     X\r\n\r\nDEC     Type\r\n001     Y\r\n" .. RULE
      return block .. "\r\n\r\n" .. PROMPT, true
    end

    --- Feeds text in pieces, sometimes with time between them.
    local function feed(text)
      local at = 1
      while at <= #text do
        local length = random(3) == 1 and #text or random(9)
        session:feed(text:sub(at, at + length - 1))
        at = at + length
        if random(5) == 1 then
          Local.advance(random(40))
        end
      end
    end

    local function open()
      conn = {
        tokens = 0,
        opened = Local.now(),
        wrote = false,
        ready = false,
        prompted = false,
        echoing = false,
        verdict = false,
        borneOut = false,
      }
      connections = connections + 1
      inFlight = nil
      session:open()
      local greeting = random(5)
      if greeting == 1 then
        feed(BANNER)
      elseif greeting == 2 then
        -- Behind the CR, which goes out 300 ms after the connection opens.
        Local.advance(300 + random(600))
        feed(BANNER)
      elseif greeting == 3 then
        feed(PROMPT)
      elseif greeting == 4 then
        -- Cut in two by a pause longer than the CR waits for.
        local cut = random(#BANNER - 1)
        session:feed(BANNER:sub(1, cut))
        Local.advance(300 + random(900))
        session:feed(BANNER:sub(cut + 1))
        split = split + 1
      end
    end

    open()
    for _ = 1, 60 + random(60) do
      local action = random(20)
      if not session:isOpen() then
        if action <= 10 then
          open()
        else
          Local.advance(2000)
        end
      elseif action <= 10 then
        local text, prompted = output()
        local behind = conn.wrote
        if conn.tokens > 0 and text:find("Exit guest", 1, true) then
          conn.verdict = true
        end
        feed(text)
        if prompted and behind then
          conn.prompted = true
        end
      elseif action <= 12 then
        request()
      elseif action <= 19 then
        Local.advance(({ 5, 20, 50, 100, 300, 1000, 5300, 20000 })[random(8)])
      elseif random(3) == 1 then
        session:transportLost()
        session:close("Connection closed by the controller")
        Local.advance(2000)
        open()
      end
      for _, record in ipairs(requests) do
        if record.settled > 1 then
          found.add(run, "a request settled more than once")
        end
        if record.lines and not record.checked then
          record.checked = true
          local foreign = #record.lines == 0
          local cut = false
          for _, line in ipairs(record.lines) do
            local who, whose = line:match("^%[SUCCESS%](%a+) (.*)$")
            if whose and whose ~= record.command then
              -- Another client's command that is what the echo of the command
              -- in flight would be, cut short.
              local start = #whose < #record.command and record.command:sub(1, #whose) == whose
              if who == "other" and start and #whose >= 48 then
                cut = true
              else
                foreign = true
              end
            elseif line:match("^junk") or line:match("Exit guest") then
              foreign = true
            end
          end
          if foreign and record.echoing then
            found.add(run, "another command's output taken for a reply on a connection seen to echo")
          elseif cut and record.echoing then
            cutAlike = cutAlike + 1
          end
        end
      end
    end
    Local.advance(TEN_MINUTES)
    if session:isOpen() and not session:isReady() then
      found.add(run, "neither ready nor closed after ten quiet minutes")
    end
    if session:isReady() and session:pendingCount() ~= 0 then
      found.add(run, "ready with a request still waiting after ten quiet minutes")
    end
    session:close("Done")
    for _, record in ipairs(requests) do
      if record.settled ~= 1 then
        found.add(run, "a request settled " .. record.settled .. " times")
      end
      failed = failed + ((record.lines == nil) and 1 or 0)
    end
    -- The next run is another controller.
    session:forgetRefusal()
    Local.advance(1000)
  end

  T.eq(RUNS .. " runs: everything held", found.list, {})
  T.check("on enough connections to mean something", connections > RUNS, connections)
  T.check("EXITGUEST was written in them", tokens > 20, tokens)
  T.check("some of it on one unanswered CR", early > 5, early)
  T.check("greetings were cut in two by a pause", split > 50, split)
  T.check("replies were delivered", delivered > 500, delivered)
  T.check("many on connections that had been seen to echo", echoed > 100, echoed)
  T.check("and requests failed too", failed > 100, failed)
  T.check("other clients typed commands that start as the one in flight does", alike > 60, alike)
  T.check("some of them what its echo cut short would be, and taken for it", cutAlike > 5, cutAlike)
end

T.section("EXITGUEST on one unanswered CR, over connections that end every way")
do
  -- Connections that are greeted and then silent, to a command line in guest
  -- mode or to one at its prompt that was only slow, with what follows EXITGUEST
  -- and how the connection ends drawn at random. Some stay silent through two
  -- rounds of CR and status request and one more CR, where EXITGUEST is written
  -- although it is ruled out on one unanswered CR. The test keeps its own
  -- account of whether a connection bore EXITGUEST out, of whether a close falls
  -- within 5 s of the CR that ended its line, and of what rules EXITGUEST out.
  local VERDICT = "\r\n[SUCCESS]Exit guest.\r\n"
  local GPIO = "TOV GET GPIO 1 LEVEL"
  local OWN = "[SUCCESS]Get GPIO 01 real input level 1."
  local FOREIGN = "TOV SET DEC 002 SWITCH 001 AUDIO\r\n[SUCCESS]Set decoder 002 audio from encoder 001.\r\n\r\n"
    .. PROMPT
  local RUNS = 400
  local random = generator(11)
  local found = collector()
  local early, again, closes, blames, ready = 0, 0, 0, 0, 0
  local late, lateBorne, held = 0, 0, 0

  for run = 1, RUNS do
    local conn
    -- Every EXITGUEST written and every close put down to one, oldest first.
    local history = {}
    local session

    --- Why EXITGUEST on one unanswered CR is ruled out now, by the test's own
    --- account: in the last ten minutes a connection closed on EXITGUEST, or one
    --- was written that its connection has not borne out, or that was written
    --- while it was ruled out already.
    --- @return string|nil why The reason, or nil when nothing rules it out.
    local function ruledOut()
      for index = #history, 1, -1 do
        local event = history[index]
        if Local.now() - event.at >= TEN_MINUTES then
          break
        end
        if event.hungUp then
          return "a connection that closed on it"
        elseif not event.conn.borneOut then
          return "one that was not borne out"
        elseif not event.free then
          return "one written while it was ruled out"
        end
      end
      return nil
    end

    session = Session:new({
      name = "Exit" .. run,
      write = function(data)
        if data == "EXITGUEST" then
          if conn.token then
            found.add(run, "EXITGUEST written twice on one connection")
          end
          conn.token = Local.now()
          local why = ruledOut()
          if Local.now() - conn.opened < 50 * 1000 then
            early = early + 1
            if why then
              found.add(run, "EXITGUEST on one unanswered CR within ten minutes of " .. why)
            elseif #history > 0 and Local.now() - history[#history].at < TEN_MINUTES then
              again = again + 1
            end
          else
            late = late + 1
          end
          history[#history + 1] = { at = Local.now(), conn = conn, free = why == nil }
        elseif data == "\r" and conn.token and not conn.lineEnded then
          conn.lineEnded = Local.now()
        end
      end,
      onReady = function()
        ready = ready + 1
      end,
    })

    --- Feeds what follows EXITGUEST, noting whether the first of it is a verdict in the second.
    local function after(text)
      if conn.token and conn.verdict == nil then
        conn.verdict = text:match("^%s*%[%u+%]") ~= nil and Local.now() - conn.token < 1000
      end
      session:feed(text)
    end

    --- Asks for something and answers it one way or another.
    local function command()
      local how = random(4)
      local settled, lines = false, nil
      session:request(GPIO, { timeoutMs = 2000 }):next(function(reply)
        settled, lines = true, reply
      end, function()
        settled = true
      end)
      if how == 1 then
        session:feed(GPIO .. "\r\n" .. OWN .. "\r\n\r\n" .. PROMPT)
      elseif how == 2 then
        session:feed(OWN .. "\r\n\r\n" .. PROMPT)
      elseif how == 3 then
        session:feed(FOREIGN)
      end
      if not settled then
        Local.advance(2000)
        session:feed("\r\n" .. PROMPT)
        Local.advance(400)
        conn.spoiled = true
      elseif not conn.answered then
        conn.answered = true
        -- Borne out: the verdict for EXITGUEST alone, then the first command
        -- answered being answered with its own echo in front.
        conn.borneOut = conn.verdict == true and not conn.spoiled and how == 1 and lines ~= nil
        if conn.borneOut and conn.late then
          lateBorne = lateBorne + 1
        end
      end
    end

    for _ = 1, 3 + random(7) do
      conn = { opened = Local.now() }
      session:open()
      local greeted = random(10) > 1
      if greeted then
        session:feed(BANNER)
      end
      Local.advance(300)
      if random(5) == 1 then
        Local.advance(40)
        session:feed("\r\n" .. PROMPT)
        Local.advance(400)
      else
        Local.advance(5300)
        local why = ruledOut()
        if greeted and not why and not conn.token then
          found.add(run, "EXITGUEST not written on a greeted connection's unanswered CR, nothing ruling it out")
        end
        if greeted and why == "one written while it was ruled out" then
          -- All that rules it out is that the last one, borne out, does not count.
          held = held + 1
        end
        if not conn.token and random(3) == 1 then
          -- Silent still: a status request, a second round, and one more CR.
          Local.advance(20000 + 25300 + 5300)
          conn.late = conn.token ~= nil
        end
      end
      if conn.token then
        local reaction = random(6)
        local at = ({ 50, 300, 900 })[random(3)]
        if reaction <= 2 then
          -- Guest mode: the verdict for EXITGUEST alone, then a prompt for the CR.
          Local.advance(at)
          after(VERDICT)
          Local.advance(40)
          session:feed("\r\n" .. PROMPT)
          Local.advance(400 + at)
        elseif reaction == 3 then
          -- Guest mode that reads whole lines: the verdict behind the CR.
          Local.advance(1050)
          after(VERDICT)
          Local.advance(40)
          session:feed("\r\n" .. PROMPT)
          Local.advance(1500)
        elseif reaction == 4 then
          Local.advance(at)
          after(FOREIGN)
        elseif reaction == 5 then
          -- A verdict with no echo in front of it, and its prompt.
          Local.advance(at)
          after("[SUCCESS]Set decoder 002 audio from encoder 001.\r\n\r\n" .. PROMPT)
          Local.advance(40)
          session:feed("\r\n" .. PROMPT)
          Local.advance(400 + at)
        end
      end
      for _ = 1, random(3) - 1 do
        if session:isReady() then
          command()
        end
      end
      local ending = random(4)
      if ending == 1 then
        Local.advance(({ 30, 700, 3000, 4500, 5200, 9000 })[random(6)])
      elseif ending == 2 then
        Local.advance(60 * 1000)
      end
      if ending <= 3 and session:isOpen() then
        -- The controller closes the connection.
        local expected = conn.token ~= nil and Local.now() - (conn.lineEnded or conn.token) < 5000
        closes = closes + 1
        local blamed = session:transportLost()
        if blamed ~= expected then
          found.add(
            run,
            "a close " .. (blamed and "" or "not ") .. "put down to EXITGUEST against the test's reckoning"
          )
        end
        if blamed then
          blames = blames + 1
          history[#history + 1] = { at = Local.now(), hungUp = true }
        end
        session:close("Connection closed by the controller")
      else
        session:close("Reconnecting")
      end
      Local.advance(({ 2000, 2000, 2000, 60 * 1000, 5 * 60 * 1000 })[random(5)])
    end
    session:forgetRefusal()
    Local.advance(1000)
  end

  T.eq(RUNS .. " runs: everything held", found.list, {})
  T.check("EXITGUEST went out on one unanswered CR", early > RUNS, early)
  T.check("and again inside ten minutes where the first had been borne out", again > 10, again)
  T.check("and after two rounds and a CR", late > 50, late)
  T.check("where it was borne out as well", lateBorne > 10, lateBorne)
  T.check("and a connection found silent after that was still ruled out by what came before it", held > 5, held)
  T.check("connections became ready", ready > RUNS, ready)
  T.check("connections were closed on the session", closes > RUNS, closes)
  T.check("some of them within 5 s of the CR that ended EXITGUEST's line", blames > 30, blames)
end

--- What of a read the session was fed can show the controller at a normal prompt: all of it, or what follows a
--- late greeting in it, whose own prompt answers nothing. A greeting holds the title, or, from an emulator that
--- greets with the prompt alone, ends where the read says. That one has no Telnet options in front of it, so the
--- read reaches the session as it was sent.
--- @param text string What the session was fed.
--- @param client table|nil The emulator's client the session reads from.
--- @param banner any The emulator's greeting option.
--- @return string rest What can show a prompt.
--- @return boolean late Whether the read carried the greeting.
local function behindGreeting(text, client, banner)
  local _, title = text:find(TITLE, 1, true)
  if title then
    local _, prompt = text:find(PROMPT, title, true)
    return prompt and text:sub(prompt + 1) or "", true
  end
  local greetingEnd = client and client.greetingEnd
  if greetingEnd and banner == "prompt" then
    return text:sub(greetingEnd + 1), true
  end
  return text, false
end

T.section("The whole connection, on a controller with random habits")
do
  local OURS = {
    "TOV GET STATUS",
    "TOV GET DEC 001 STATUS",
    "TOV SET DEC 001 SWITCH 002 VIDEO",
    "TOV SET DEC 001 SWITCH 999 VIDEO",
    "TOV GET GPIO 1 LEVEL",
    "TOV SET DEC 001 OUTPUT OFF",
    "TOV GET ENC 001 STATUS",
  }
  local THEIRS = {
    "TOV GET STATUS\r",
    "TOV GET DEC 002 STATUS\r",
    "TOV FOO\r",
    "\r",
    "TOV SET DEC 002 SWITCH 001 AUDIO\r",
    "TOV GET SEARCH STATUS\r",
    "TOV GE",
  }
  local SEEDS = 100
  local found = collector()
  local stats =
    { connections = 0, tokens = 0, inGuest = 0, atPrompt = 0, settled = 0, ready = 0, late = 0, echoing = 0 }

  for seed = 1, SEEDS do
    local random = generator(1000 + seed)
    local function pick(list)
      return list[random(#list)]
    end
    local emu = Fixtures.emulator({
      echo = pick({ true, true, true, "fragments", false }),
      banner = pick({ true, true, true, "prompt", false }),
      bannerDelayMs = pick({ 0, 100, 250, 1200 }),
      answerDelayMs = pick({ 0, 30, 100, 600, 3500, 9000 }),
      promptDelayMs = pick({ 0, 0, 300 }),
      answerBlank = pick({ true, true, true, false }),
      exitAtPrompt = pick({ "close", "close", "close", "success", "error", "silent" }),
      exitInGuest = pick({ "success", "success", "success", "close", "refuse" }),
      promptAfterExit = pick({ false, false, true }),
      exitMatch = pick({ "anywhere", "anywhere", "write", "line" }),
    })
    local net = Fixtures.network(emu, { latencyMs = pick({ 1, 5, 20, 80 }), separateReads = pick({ true, false }) })
    if random(100) <= 35 then
      -- Configured long enough ago for the decoder's guest listener to be back.
      emu.decoders[1].guest = { enabled = true, baudIndex = 5, bits = "8n1" }
      emu:receive("TOV SET DEC 001 GUEST\r")
    end
    local readyCount, lastState = 0, nil
    local controller = Controller:new({
      onReady = function()
        readyCount = readyCount + 1
      end,
      onState = function(state)
        lastState = state
      end,
    })
    controller:configure({ method = "Network", host = "emulator", port = 23, serialBinding = 1 })

    -- The session's own view of its connection: what it wrote, and what it had
    -- been sent by then.
    local session = controller._session
    local conn = { wrote = false, prompted = false, ready = false, tokens = 0, opened = 0, echoing = false, since = "" }
    local lastEarlyAtPrompt = nil
    local open, feed, write = session.open, session.feed, session._write
    session.open = function(self, ...)
      conn = {
        wrote = false,
        prompted = false,
        ready = false,
        tokens = 0,
        opened = Local.now(),
        echoing = false,
        since = "",
      }
      stats.connections = stats.connections + 1
      return open(self, ...)
    end
    session.feed = function(self, text, ...)
      conn.since = conn.since .. (text or "")
      if conn.wrote and text then
        local rest, late = behindGreeting(text, controller._tcp._client, emu.banner)
        if late then
          stats.late = stats.late + 1
        end
        if rest:find("X4UH-CB>", 1, true) then
          conn.prompted = true
        end
      end
      return feed(self, text, ...)
    end
    session._write = function(data)
      if data:find("EXITGUEST", 1, true) then
        conn.tokens = conn.tokens + 1
        stats.tokens = stats.tokens + 1
        local onOneCr = Local.now() - conn.opened < 50 * 1000
        if data ~= "EXITGUEST" then
          found.add(seed, "EXITGUEST written with something else")
        end
        if conn.tokens > 1 then
          found.add(seed, "EXITGUEST written twice on one connection")
        end
        if session._everReady then
          found.add(seed, "EXITGUEST on a connection the session had been ready on")
        end
        if conn.prompted then
          found.add(seed, "EXITGUEST after a prompt had arrived behind the session's first write")
        end
        if emu.console.guest then
          stats.inGuest = stats.inGuest + 1
        else
          stats.atPrompt = stats.atPrompt + 1
          if onOneCr and emu.exitAtPrompt == "close" then
            if lastEarlyAtPrompt and Local.now() - lastEarlyAtPrompt < TEN_MINUTES then
              found.add(seed, "EXITGUEST on one unanswered CR twice at a normal prompt within ten minutes")
            end
            lastEarlyAtPrompt = Local.now()
          end
        end
      end
      conn.wrote = true
      conn.since = ""
      return write(data)
    end

    controller:start()
    local other = nil
    local requests = {}
    local function theirs()
      if not other or not other.open or other.hungUp then
        other = net.connect()
        Local.advance(30)
      end
      return other.open and not other.hungUp and other or nil
    end
    for _ = 1, 4 + random(36) do
      Local.advance(pick({ 1, 10, 60, 300, 1500, 4000, 9000, 30000 }))
      local dice = random(100)
      if dice <= 35 and controller:isReady() then
        local record = { command = pick(OURS), settled = 0 }
        requests[#requests + 1] = record
        controller:request(record.command, { timeoutMs = pick({ 1000, 5000, 15000 }) }):next(function(lines)
          record.settled = record.settled + 1
          record.lines = lines
          record.echoing = conn.echoing
          stats.echoing = stats.echoing + (conn.echoing and 1 or 0)
          -- The first thing the controller said after the command was written
          -- was the command: its reply opened with its echo.
          if opensWith(conn.since, record.command) then
            conn.echoing = true
          end
        end, function()
          record.settled = record.settled + 1
        end)
      elseif dice <= 65 then
        local client = theirs()
        if client then
          client:Write(pick(THEIRS))
        end
      elseif dice <= 70 then
        local client = theirs()
        if client then
          client:Write("TOV SET DEC 001 GUEST ON BR 5 BIT 8n1\r")
          C4:SetTimer(1100, function()
            if client.open and not client.hungUp then
              client:Write("TOV SET DEC 001 GUEST\r")
            end
          end)
        end
      elseif dice <= 73 and other and other.open and not other.hungUp then
        other:Write("EXITGUEST")
      end
    end
    Local.advance(200 * 1000)

    for _, record in ipairs(requests) do
      stats.settled = stats.settled + 1
      if record.settled ~= 1 then
        found.add(seed, "a request settled " .. record.settled .. " times")
      end
      local first = record.lines and record.lines[1]
      if first and first:match("^TOV ") and first ~= record.command and record.echoing then
        found.add(seed, "another command's output taken for a reply on a connection seen to echo")
      end
    end
    stats.ready = stats.ready + readyCount
    if lastState ~= "connected" and lastState ~= "connecting" and lastState ~= "disconnected" then
      found.add(seed, "ended in state " .. tostring(lastState))
    end
    if lastState == "connected" and controller:pendingCount() ~= 0 then
      found.add(seed, "connected with work still waiting")
    end
    controller:stop()
    net.restore()
    session:forgetRefusal()
    Local.advance(1000)
  end

  T.eq(SEEDS .. " controllers: everything held", found.list, {})
  T.check("over many connections", stats.connections > SEEDS, stats.connections)
  T.check("that became ready", stats.ready > SEEDS, stats.ready)
  T.check("EXITGUEST left guest mode", stats.inGuest > 20, stats.inGuest)
  T.check("and sometimes found a normal prompt", stats.atPrompt > 0, stats.atPrompt)
  T.check("greetings arrived behind the CR", stats.late > 0, stats.late)
  T.check("requests were made and settled", stats.settled > 3 * SEEDS, stats.settled)
  T.check("many of them answered on connections that had been seen to echo", stats.echoing > SEEDS, stats.echoing)
end

T.section("A late greeting that is the prompt alone answers nothing")
do
  -- The controller greets with the prompt alone, after the session's first CR,
  -- behind another client's half-typed line. Then a client puts the command line
  -- in guest mode, and the session leaves it with EXITGUEST after two silent
  -- rounds, as it should.
  local emu = Fixtures.emulator({ banner = "prompt", bannerDelayMs = 1200, answerBlank = false })
  local net = Fixtures.network(emu, { latencyMs = 20 })
  local other = net.connect()
  Local.advance(1300)
  local controller = Controller:new({ onReady = function() end, onState = function() end })
  controller:configure({ method = "Network", host = "emulator", port = 23, serialBinding = 1 })
  local session = controller._session
  local wrote, prompted, greetings, exits, inGuest, promptedAtExit = false, false, 0, 0, 0, nil
  local feed, write = session.feed, session._write
  session.feed = function(self, text, ...)
    if wrote and text then
      local rest, late = behindGreeting(text, controller._tcp._client, emu.banner)
      greetings = greetings + (late and 1 or 0)
      prompted = prompted or rest:find("X4UH-CB>", 1, true) ~= nil
    end
    return feed(self, text, ...)
  end
  session._write = function(data)
    if data:find("EXITGUEST", 1, true) then
      exits = exits + 1
      inGuest = inGuest + (emu.console.guest and 1 or 0)
      promptedAtExit = prompted
    end
    wrote = true
    return write(data)
  end
  controller:start()
  Local.advance(1000)
  other:Write("TOV GE")
  Local.advance(2000)
  emu.console.guest = { kind = "DEC", id = 1 }
  Local.advance(120 * 1000)
  T.eq("the greeting arrives behind the session's first CR", greetings, 1)
  T.eq("and its prompt is the only one behind it before EXITGUEST", promptedAtExit, false)
  T.eq("EXITGUEST goes out once, in guest mode", { exits, inGuest }, { 1, 1 })
  T.eq("and the session is ready", controller:getState(), "connected")
  controller:stop()
  net.restore()
  session:forgetRefusal()
  Local.advance(1000)
end

T.section("Exchanges in guest mode, on a controller with random habits")
do
  local OURS = {
    "TOV GET GPIO 1 LEVEL",
    "TOV SET DEC 001 SWITCH 002 VIDEO",
    "TOV SET DEC 001 SWITCH 999 VIDEO",
    "TOV SET DEC 001 OUTPUT OFF",
    "TOV GET STATUS",
  }
  -- Replies only this session's commands, and its own entries, draw.
  local OWN_REPLIES = {
    "Get GPIO 01 real input level",
    "decoder 001 video from encoder",
    "Encoder 999 does not exist",
    "decoder 001 output off",
    "Enable decoder 001 serial guest mode first",
  }
  local THEIRS = { "TOV GET STATUS\r", "TOV FOO\r", "\r", "TOV SET DEC 002 SWITCH 001 AUDIO\r", "TOV GE" }
  local SERIAL = { "PWR?\r", "VOL 22\r", "\0\255x", "ab EXIT", "GUEST\r", "say exitguest\r", "INPUT HDMI1\r" }
  local P = Session.Priority
  local PRIORITIES = { P.URGENT, P.HIGH, P.NORMAL, P.LOW }
  local SEEDS = 100
  local found = collector()
  local stats = { exchanges = 0, written = 0, refused = 0, stays = 0, delivered = 0, requests = 0 }

  for seed = 1, SEEDS do
    local random = generator(5000 + seed)
    local function pick(list)
      return list[random(#list)]
    end
    local emu = Fixtures.emulator({
      echo = pick({ true, true, true, "fragments", false }),
      answerDelayMs = pick({ 0, 30, 100, 600, 3500 }),
      promptDelayMs = pick({ 0, 0, 300 }),
      exitInGuest = pick({ "success", "success", "success", "close" }),
      promptAfterExit = pick({ false, false, true }),
      exitMatch = pick({ "anywhere", "anywhere", "write", "line" }),
      decoders = { [1] = { device = pick({ "echo", "echo", false }) }, [2] = {} },
    })
    if random(100) <= 70 then
      emu.decoders[1].guest = { enabled = true, baudIndex = 5, bits = "8n1" }
    end
    if random(100) <= 15 then
      emu.decoders[1].guestPortDown = true
    end
    local net = Fixtures.network(emu, { latencyMs = pick({ 1, 5, 20, 80 }), separateReads = pick({ true, false }) })
    local controller = Controller:new({ onReady = function() end, onState = function() end })
    controller:configure({ method = "Network", host = "emulator", port = 23, serialBinding = 1 })
    local session = controller._session
    local write = session._write
    session._write = function(data)
      if session._guest and data:find("EXITGUEST", 1, true) then
        stats.stays = stats.stays + 1
        if data ~= "EXITGUEST" then
          found.add(seed, "an exchange's EXITGUEST written with something else")
        end
      end
      return write(data)
    end
    -- Stays begun so far, and for each command how many had begun when it was queued.
    local entered, queuedAt = 0, {}
    local guestEntered = session._guestEntered
    session._guestEntered = function(self)
      local before = self._state
      guestEntered(self)
      if before ~= "guest" and self._state == "guest" then
        entered = entered + 1
      end
    end
    local send = session._send
    session._send = function(self, data)
      local request = self._inFlight
      if request and queuedAt[request] and entered - queuedAt[request] >= 2 then
        found.add(seed, "a command waited through two stays begun after it was queued")
      end
      return send(self, data)
    end
    controller:start()

    local other, records, requests = nil, {}, {}
    for _ = 1, 4 + random(40) do
      Local.advance(pick({ 1, 10, 60, 300, 1500, 4000 }))
      local dice = random(100)
      if dice <= 45 and session:isOpen() then
        local record = { settled = 0, received = {} }
        records[#records + 1] = record
        controller
          :exchange("DEC", 1, pick(SERIAL), {
            deliver = function(bytes)
              record.received[#record.received + 1] = bytes
            end,
            waitMs = pick({ 200, 1000, 3000 }),
            priority = pick({ P.HIGH, P.HIGH, P.NORMAL }),
          })
          :next(function()
            record.settled = record.settled + 1
            stats.written = stats.written + 1
          end, function(err)
            record.settled = record.settled + 1
            if type(err) == "table" and err.refused then
              stats.refused = stats.refused + 1
            end
          end)
      elseif dice <= 75 and session:isOpen() then
        local record = { settled = 0 }
        requests[#requests + 1] = record
        local length = #session._queue
        controller
          :request(pick(OURS), { timeoutMs = pick({ 1000, 5000 }), priority = pick(PRIORITIES) })
          :next(function()
            record.settled = record.settled + 1
          end, function()
            record.settled = record.settled + 1
          end)
        if #session._queue > length then
          queuedAt[session._queue[#session._queue]] = entered
        end
      elseif dice <= 92 then
        if not other or not other.open or other.hungUp then
          other = net.connect()
          Local.advance(30)
        end
        if other.open and not other.hungUp then
          other:Write(pick(THEIRS))
        end
      elseif other and other.open and not other.hungUp then
        other:Write("EXITGUEST")
      end
    end
    Local.advance(200 * 1000)

    for _, record in ipairs(requests) do
      stats.requests = stats.requests + 1
      if record.settled ~= 1 then
        found.add(seed, "a request settled " .. record.settled .. " times")
      end
    end
    for _, record in ipairs(records) do
      stats.exchanges = stats.exchanges + 1
      if record.settled ~= 1 then
        found.add(seed, "an exchange settled " .. record.settled .. " times")
      end
      local received = table.concat(record.received)
      stats.delivered = stats.delivered + #received
      if emu.echo == false then
        received = ""
      end
      for _, reply in ipairs(OWN_REPLIES) do
        if received:find(reply, 1, true) then
          found.add(seed, "a reply to this session's own command handed to an exchange's receiver")
        end
      end
      if received:find("X4UH-CB>", 1, true) and not received:find("TOV", 1, true) then
        found.add(seed, "the command line's prompt handed to an exchange's receiver")
      end
    end
    local state = controller:getState()
    if state ~= "connected" and state ~= "connecting" and state ~= "disconnected" then
      found.add(seed, "ended in state " .. tostring(state))
    end
    if state == "connected" and controller:pendingCount() ~= 0 then
      found.add(seed, "connected with work still waiting")
    end
    if state == "connected" and session._guest then
      found.add(seed, "connected and still in a stay")
    end
    controller:stop()
    net.restore()
    session:forgetRefusal()
    Local.advance(1000)
  end

  T.eq(SEEDS .. " controllers: everything held", found.list, {})
  T.check("exchanges were made and settled", stats.exchanges > SEEDS, stats.exchanges)
  T.check("many went out in guest mode", stats.written > SEEDS, stats.written)
  T.check("and left it with EXITGUEST", stats.stays > SEEDS / 2, stats.stays)
  T.check("some were refused, to go another way", stats.refused > 0, stats.refused)
  T.check("devices answered", stats.delivered > 0, stats.delivered)
  T.check("and commands were made between them", stats.requests > SEEDS, stats.requests)
end

T.finish()
