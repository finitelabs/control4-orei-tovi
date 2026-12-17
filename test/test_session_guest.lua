-- Pins the session's guest-mode exchange, fed the bytes an X4UH-CB on firmware
-- 1.10.03 sends. An exchange is queued like a command. The entry, TOV SET DEC
-- ddd GUEST, is taken once its echo is followed by 300 ms of quiet with no
-- prompt; an [ERROR] line and a prompt is a refusal, and a prompt alone too.
-- Bytes that end a line, with CR, LF or CR LF, are sent behind a line end of
-- their own: the last stay's EXITGUEST came out of the port too, and would stand
-- in front of them. What the device says to it in 250 ms is passed over. Then the
-- bytes go out as they are, with no CR added, what arrives goes to the receiver
-- as it arrives, and sends for the same port go out in the same stay while
-- nothing else waits. The stay ends the reply wait after the last write, or 200 ms
-- after the device has answered when other work waits, or 300 ms after the last
-- write when a route waits and the device has not answered. A route goes ahead
-- of serial sends, but no more than eight urgent commands go ahead of any one,
-- and what waited through a stay runs before the next stay begins. EXITGUEST goes
-- out alone, bytes ahead of its verdict still go to the receiver, and only
-- behind the verdict does a bare CR bring the prompt back. With no verdict in a
-- second, the CR goes out anyway and the session synchronizes as after a
-- timeout. Bytes that hold EXITGUEST, in any letter case, alone or joined to the
-- end of the last write, are refused before anything is written. Another
-- client's EXITGUEST ends the stay with no token from this session.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_session_guest.lua)

local T = require("testlib")
local Local = require("c4_local")
local Session = require("tovi.session")
local log = require("lib.logging")

local RULE = string.rep("=", 64)
local BANNER = "\r\n"
  .. RULE
  .. "\r\nWelcome To X4UH-CB Terminal Control System\r\nFW Version: 1.10.03\r\n"
  .. 'Type "HELP" For More Information\r\n'
  .. RULE
  .. "\r\nX4UH-CB> "
local PROMPT = "X4UH-CB> "
local ENTRY = "TOV SET DEC 003 GUEST"
--- What a controller in guest mode answers EXITGUEST with.
local EXITED = "\r\n[SUCCESS]Exit guest.\r\n"

local sessions = 0

--- A session on a controller that echoes, synchronized and seen to echo.
local function ready()
  sessions = sessions + 1
  local h = { writes = {}, received = {} }
  h.session = Session:new({
    name = "Guest" .. sessions,
    write = function(data)
      h.writes[#h.writes + 1] = data
    end,
  })
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  h.session:feed("\r\n" .. PROMPT)
  Local.advance(400)
  h.session:request("TOV GET GPIO 1 LEVEL")
  h.session:feed("TOV GET GPIO 1 LEVEL\r\n[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\n" .. PROMPT)
  h.writes = {}
  --- Queues bytes for decoder 3's port.
  function h.send(bytes, opts)
    opts = opts or {}
    local result = {}
    h.session
      :exchange("DEC", opts.id or 3, bytes, {
        deliver = function(received)
          h.received[#h.received + 1] = received
        end,
        waitMs = opts.waitMs,
        priority = opts.priority,
      })
      :next(function()
        result.ok = true
      end, function(err)
        result.err = err
      end)
    return result
  end
  --- What has been written since the last call.
  function h.wrote()
    local writes = h.writes
    h.writes = {}
    return writes
  end
  return h
end

--- Runs fn with logging on and returns what it printed.
local function logged(fn)
  log:setLogMode("Print")
  local ok, err, output = T.capture(fn)
  log:setLogMode("")
  if not ok then
    error(err, 0)
  end
  return output
end

--- Enters guest mode for an exchange: the entry's echo, then quiet, and for a line
--- the line end that goes out first, which is taken off what was written.
local function enter(h, bytes, opts)
  local result = h.send(bytes, opts)
  h.session:feed(ENTRY .. "\r\n")
  Local.advance(300)
  if bytes:sub(-1) == "\r" then
    T.eq("a line end goes out first", table.remove(h.writes), "\r")
    Local.advance(250)
  end
  return result
end

--- Leaves: the verdict on EXITGUEST, then the prompt for the CR behind it, then the quiet after it.
local function leave(h)
  h.session:feed(EXITED)
  h.session:feed("\r\n" .. PROMPT)
  Local.advance(400)
end

T.section("An exchange: entry, bytes, reply, EXITGUEST alone, then a CR")
do
  local h = ready()
  local result = h.send("ka 01 ff\r")
  T.eq("the entry goes out like a command", h.wrote(), { ENTRY .. "\r" })
  h.session:feed(ENTRY .. "\r\n")
  Local.advance(299)
  T.eq("its echo is not enough", h.wrote(), {})
  Local.advance(1)
  T.eq("300 ms of quiet behind it is guest mode, and a line end goes out", h.wrote(), { "\r" })
  Local.advance(249)
  T.eq("which the device gets 250 ms to answer", h.wrote(), {})
  Local.advance(1)
  T.eq("then the bytes, as they are", h.wrote(), { "ka 01 ff\r" })
  T.eq("and the exchange is done", result.ok, true)
  T.falsy("the session takes no commands meanwhile", h.session:isReady())
  h.session:feed("a 01 OK")
  h.session:feed("\0\r01x")
  T.eq("what arrives goes to the receiver as it arrives, NUL and all", h.received, { "a 01 OK", "\0\r01x" })
  Local.advance(999)
  T.eq("for a second after the write", h.wrote(), {})
  Local.advance(1)
  T.eq("then EXITGUEST, alone", h.wrote(), { "EXITGUEST" })
  h.session:feed("x\r\n[SUCCESS]Exit gu")
  T.eq("bytes ahead of the verdict wait for it", #h.received, 2)
  h.session:feed("est.\r\n")
  T.eq("and are the device's", h.received[3], "x")
  T.eq("behind the verdict, a bare CR", h.wrote(), { "\r" })
  h.session:feed("\r\n" .. PROMPT)
  Local.advance(400)
  T.eq("the prompt and the quiet after it bring the command line back", h.session:isReady(), true)
  local reply = {}
  h.session:request("TOV GET GPIO 1 LEVEL"):next(function(lines)
    reply = lines
  end)
  h.session:feed("TOV GET GPIO 1 LEVEL\r\n[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\n" .. PROMPT)
  T.eq("commands go on", reply[1], "[SUCCESS]Get GPIO 01 real input level 1.")
end

T.section("The line the last EXITGUEST left unfinished")
do
  --- What goes out in a stay for some bytes.
  local function sent(bytes)
    local h = ready()
    h.send(bytes)
    h.session:feed(ENTRY .. "\r\n")
    Local.advance(550)
    return { unpack(h.wrote(), 2) }
  end
  T.eq("is ended as the bytes end theirs: LF", sent("PWR?\n"), { "\n", "PWR?\n" })
  T.eq("CR LF", sent("PWR?\r\n"), { "\r\n", "PWR?\r\n" })
  T.eq("or left alone where they end none", sent("\170\017\001\018"), { "\170\017\001\018" })

  --- Waiting for what the device says to the line end.
  local function ending()
    local h = ready()
    local result = h.send("PWR?\r")
    h.session:feed(ENTRY .. "\r\n")
    Local.advance(300)
    h.wrote()
    return h, result
  end

  local h, result = ending()
  h.session:feed("ERR\r")
  local second = h.send("VOL?\r")
  h.session:request("TOV GET STATUS")
  Local.advance(249)
  T.eq("nothing goes out while the device may object, whatever waits", h.wrote(), {})
  T.eq("and nothing is done", { result.ok, second.ok }, {})
  Local.advance(1)
  T.eq("then both sends do", h.wrote(), { "PWR?\r", "VOL?\r" })
  T.eq("and are done", { result.ok, second.ok }, { true, true })
  T.eq("what it said to the line end is not delivered", h.received, {})
  h.session:feed("PWR=ON\r")
  T.eq("its answer is", h.received, { "PWR=ON\r" })

  h, result = ending()
  h.session:feed(EXITED)
  T.eq("another client's EXITGUEST ends the stay", h.wrote(), { "\r" })
  T.eq("and the bytes may go another way", result.err, {
    refused = true,
    message = "The controller did not enter guest mode",
  })
  Local.advance(250)
  T.eq("they are not written", h.wrote(), {})
  h.session:feed("\r\n" .. PROMPT)
  Local.advance(600)
  h.session:request("TOV GET STATUS")
  T.eq("and commands go on", h.wrote(), { "TOV GET STATUS\r" })

  h, result = ending()
  h.session:close("Connection closed by the controller")
  T.eq("a connection lost meanwhile fails them", result.err, "Connection closed by the controller")
  Local.advance(1000)
  T.eq("and leaves no timer behind", h.wrote(), {})

  h = ending()
  h.session:releaseGuest()
  T.eq("a stop leaves guest mode", h.wrote(), { "EXITGUEST" })
end

T.section("A refused entry")
do
  local h = ready()
  local result = h.send("PWR\r")
  h.session:feed(ENTRY .. "\r\n[ERROR]Connect to decoder 003 guest port 6752 failed.\r\n\r\n" .. PROMPT)
  Local.advance(1000)
  T.eq("is a refusal, in the controller's words", result.err, {
    refused = true,
    message = "Connect to decoder 003 guest port 6752 failed.",
  })
  T.eq("nothing else is written", h.wrote(), { ENTRY .. "\r" })
  T.eq("and the session stays ready", h.session:isReady(), true)
  result = h.send("PWR\r")
  h.session:feed(ENTRY .. "\r\n\r\n" .. PROMPT)
  Local.advance(1000)
  T.eq("a prompt with no error is one too", result.err, {
    refused = true,
    message = "The controller did not enter guest mode",
  })
end

T.section("Bytes that hold EXITGUEST")
do
  local h = ready()
  local result = h.send("say ExitGuest\r")
  T.eq("are refused in any letter case", result.err, { refused = true, message = "The bytes hold EXITGUEST" })
  T.eq("before anything is written", h.wrote(), {})
  enter(h, "ab EXIT")
  h.wrote()
  result = h.send("GUEST cd")
  T.eq("and joined to the end of the last write in the stay", result.err.message, "The bytes hold EXITGUEST")
  T.eq("which is not written either", h.wrote(), {})
  result = h.send("GUESS")
  T.eq("bytes that do not complete it go out", { result.ok, h.wrote() }, { true, { "GUESS" } })
end

T.section("Sends for the same port share the stay")
do
  local h = ready()
  local first = h.send("A\r")
  local second = h.send("B\r")
  h.session:feed(ENTRY .. "\r\n")
  Local.advance(550)
  T.eq(
    "those queued while entering go out with the first, behind one line end",
    h.wrote(),
    { ENTRY .. "\r", "\r", "A\r", "B\r" }
  )
  T.eq("both done", { first.ok, second.ok }, { true, true })
  Local.advance(500)
  h.send("C\r")
  T.eq("one sent meanwhile goes out at once", h.wrote(), { "C\r" })
  Local.advance(999)
  T.eq("and the wait starts again from it", h.wrote(), {})
  Local.advance(1)
  T.eq("then EXITGUEST", h.wrote(), { "EXITGUEST" })
  local fourth = h.send("D\r")
  leave(h)
  T.eq("one sent while leaving waits, and enters again", h.wrote(), { "\r", ENTRY .. "\r" })
  h.session:feed(ENTRY .. "\r\n")
  Local.advance(550)
  T.eq("its bytes go out then", { fourth.ok, h.wrote() }, { true, { "\r", "D\r" } })
end

T.section("Other work ends the stay once the device has answered")
do
  local h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  local route = {}
  h.session:request("TOV SET DEC 003 SWITCH 002 VIDEO"):next(function(lines)
    route = lines
  end)
  Local.advance(400)
  T.eq("no answer yet: the stay goes on", h.wrote(), {})
  h.session:feed("PWR=ON\r")
  Local.advance(199)
  T.eq("the device answered, and has not been quiet for 200 ms", h.wrote(), {})
  local other = h.send("VOL?\r")
  T.eq("a send for the port while work waits is queued, not written", h.wrote(), {})
  Local.advance(1)
  T.eq("then EXITGUEST", h.wrote(), { "EXITGUEST" })
  leave(h)
  T.eq("the command that waited goes first", h.wrote()[2], "TOV SET DEC 003 SWITCH 002 VIDEO\r")
  h.session:feed(
    "TOV SET DEC 003 SWITCH 002 VIDEO\r\n[SUCCESS]Set decoder 003 video from encoder 002.\r\n\r\n" .. PROMPT
  )
  T.eq("and is answered", route[1], "[SUCCESS]Set decoder 003 video from encoder 002.")
  T.eq("then the queued send enters again", h.wrote(), { ENTRY .. "\r" })
  h.session:feed(ENTRY .. "\r\n")
  Local.advance(550)
  T.eq("and goes out", { other.ok, h.wrote() }, { true, { "\r", "VOL?\r" } })
end

T.section("The answer that ends a stay early is to the last write")
do
  local h = ready()
  enter(h, "PWR?\r")
  h.session:feed("PWR=ON\r")
  Local.advance(100)
  h.send("VOL?\r")
  T.eq("a second write goes out before the first answer has gone quiet", h.wrote(), {
    ENTRY .. "\r",
    "PWR?\r",
    "VOL?\r",
  })
  h.session:request("TOV GET GPIO 1 LEVEL")
  Local.advance(300)
  T.eq("work waits, but the device has not answered the second write", h.wrote(), {})
  h.session:feed("VOL=22\r")
  Local.advance(200)
  T.eq("once it has, and gone quiet, the stay ends", h.wrote(), { "EXITGUEST" })
end

local URGENT, HIGH, LOW = Session.Priority.URGENT, Session.Priority.HIGH, Session.Priority.LOW
local ROUTE = "TOV SET DEC 003 SWITCH 002 VIDEO"
local GPIO_REPLY = "TOV GET GPIO 1 LEVEL\r\n[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\n" .. PROMPT

T.section("A route goes ahead of serial sends waiting for the line")
do
  local h = ready()
  h.session:request("TOV GET GPIO 1 LEVEL")
  h.send("PWR?\r", { priority = HIGH })
  h.send("PWR?\r", { id = 4, priority = HIGH })
  h.session:request("TOV SET DEC 003 CEC SEND 0436", { priority = HIGH })
  h.session:request(ROUTE, { priority = URGENT })
  h.session:request("TOV SET DEC 003 OUTPUT ON", { priority = URGENT })
  h.wrote()
  h.session:feed(GPIO_REPLY)
  T.eq("the route goes next, ahead of what was queued before it", h.wrote(), { ROUTE .. "\r" })
  h.session:feed(ROUTE .. "\r\n[SUCCESS]Set decoder 003 video from encoder 002.\r\n\r\n" .. PROMPT)
  T.eq("urgent commands keep their order", h.wrote(), { "TOV SET DEC 003 OUTPUT ON\r" })
  h.session:feed("TOV SET DEC 003 OUTPUT ON\r\n[SUCCESS]Set decoder 003 output on.\r\n\r\n" .. PROMPT)
  T.eq("then the serial send, first of what is left", h.wrote(), { ENTRY .. "\r" })

  h = ready()
  h.session:request("TOV GET GPIO 1 LEVEL")
  h.session:request("TOV GET STATUS", { priority = LOW })
  h.send("PWR?\r", { priority = HIGH })
  h.wrote()
  h.session:feed(GPIO_REPLY)
  T.eq("a serial send still goes ahead of a status poll queued before it", h.wrote(), { ENTRY .. "\r" })

  h = ready()
  h.session:request("TOV GET GPIO 1 LEVEL")
  h.session:request("TOV SET DEC 001 SWITCH 001 VIDEO", { priority = URGENT })
  h.send("PWR?\r", { priority = HIGH })
  for i = 2, 11 do
    h.session:request(string.format("TOV SET DEC %03d SWITCH 001 VIDEO", i), { priority = URGENT })
  end
  h.wrote()
  h.session:feed(GPIO_REPLY)
  local sent = {}
  for _ = 1, 10 do
    local command = h.wrote()[1]
    sent[#sent + 1] = command
    if command == ENTRY .. "\r" then
      break
    end
    h.session:feed(command .. "\n[SUCCESS]Set.\r\n\r\n" .. PROMPT)
  end
  T.eq(
    "an urgent command queued before a send does not count against it",
    sent[1],
    "TOV SET DEC 001 SWITCH 001 VIDEO\r"
  )
  T.eq("eight queued after it go ahead of it, and then it goes", { #sent, sent[#sent] }, { 10, ENTRY .. "\r" })
end

T.section("A route ends the stay for a device that does not answer")
do
  local h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  Local.advance(100)
  h.session:request(ROUTE, { priority = URGENT })
  Local.advance(199)
  T.eq("the device gets 300 ms from the write", h.wrote(), {})
  Local.advance(1)
  T.eq("then the stay ends for the route", h.wrote(), { "EXITGUEST" })
  leave(h)
  T.eq("which goes next", h.wrote(), { "\r", ROUTE .. "\r" })

  h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  Local.advance(500)
  h.session:request(ROUTE, { priority = URGENT })
  T.eq("a route asked once the 300 ms are over ends it at once", h.wrote(), { "EXITGUEST" })

  h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  Local.advance(200)
  h.send("VOL?\r")
  T.eq("a send that joins the stay", h.wrote(), { "VOL?\r" })
  h.session:request(ROUTE, { priority = URGENT })
  Local.advance(299)
  T.eq("starts the 300 ms again", h.wrote(), {})
  Local.advance(1)
  T.eq("from its write", h.wrote(), { "EXITGUEST" })

  h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  Local.advance(500)
  h.send("VOL?\r")
  Local.advance(100)
  h.session:request(ROUTE, { priority = URGENT })
  T.eq("even once the device has had its 300 ms for the write before", h.wrote(), { "VOL?\r" })
  Local.advance(199)
  T.eq("the one that joined gets its own", h.wrote(), {})
  Local.advance(1)
  T.eq("before the route ends the stay", h.wrote(), { "EXITGUEST" })

  h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  h.session:request(ROUTE, { priority = URGENT })
  Local.advance(250)
  h.session:feed("PWR=")
  Local.advance(150)
  T.eq("a device that has begun to answer is not cut off", h.wrote(), {})
  h.session:feed("ON\r")
  Local.advance(199)
  T.eq("it has 200 ms of quiet to finish in", h.wrote(), {})
  Local.advance(1)
  T.eq("as with any work waiting", { h.wrote(), table.concat(h.received) }, { { "EXITGUEST" }, "PWR=ON\r" })

  h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  h.session:request("TOV GET STATUS", { priority = LOW })
  Local.advance(999)
  T.eq("a status poll leaves a device that has not answered the whole wait", h.wrote(), {})
  Local.advance(1)
  T.eq("and the stay ends with it", h.wrote(), { "EXITGUEST" })

  h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  h.send("PWR?\r", { id = 4, priority = HIGH })
  h.session:request("TOV SET DEC 003 CEC SEND 0436", { priority = HIGH })
  Local.advance(999)
  T.eq("so do another port's send and other commands that are not urgent", h.wrote(), {})
  Local.advance(1)
  T.eq("the stay ends at the end of its wait", h.wrote(), { "EXITGUEST" })

  h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  Local.advance(800)
  h.session:feed("PWR=ON\r")
  T.eq("with nothing waiting, a reply late in the wait reaches the receiver", h.received, { "PWR=ON\r" })
  Local.advance(199)
  T.eq("and the stay goes on to its end", h.wrote(), {})
  Local.advance(1)
  T.eq("a second after the write", h.wrote(), { "EXITGUEST" })
end

T.section("What waited through a stay goes before the next one")
do
  -- A device driver that sends its next command 100 ms after each reply.
  local h = ready()
  enter(h, "ka 01 ff\r", { priority = HIGH })
  h.wrote()
  local polled = false
  h.session:request("TOV GET STATUS", { priority = LOW }):next(function()
    polled = true
  end)
  h.session:feed("a 01 OK01x")
  Local.advance(100)
  local nextSend = h.send("ka 01 ff\r", { priority = HIGH })
  T.eq("a send for the port while a poll waits is queued", h.wrote(), {})
  Local.advance(100)
  T.eq("the stay ends for the poll", h.wrote(), { "EXITGUEST" })
  leave(h)
  T.eq("which goes before the send, whose priority is higher", h.wrote(), { "\r", "TOV GET STATUS\r" })
  h.session:feed("TOV GET STATUS\r\nstatus\r\n\r\n" .. PROMPT)
  T.eq("and is answered", polled, true)
  T.eq("then the send enters again", h.wrote(), { ENTRY .. "\r" })
  h.session:feed(ENTRY .. "\r\n")
  Local.advance(550)
  T.eq("and goes out", { nextSend.ok, h.wrote() }, { true, { "\r", "ka 01 ff\r" } })
  for _ = 1, 5 do
    h.session:feed("a 01 OK01x")
    Local.advance(100)
    h.send("ka 01 ff\r", { priority = HIGH })
  end
  T.eq("with nothing else waiting, the sends after it share its stay", #h.wrote(), 5)

  h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  h.session:request("TOV GET STATUS", { priority = LOW })
  h.send("PWR?\r", { id = 4, priority = HIGH })
  h.session:feed("PWR=ON\r")
  Local.advance(200)
  T.eq("a stay that ends for another port's send", h.wrote(), { "EXITGUEST" })
  leave(h)
  T.eq("lets the poll that waited through it go first", h.wrote(), { "\r", "TOV GET STATUS\r" })

  h = ready()
  enter(h, "PWR?\r", { waitMs = 200 })
  h.wrote()
  h.session:request("TOV GET STATUS", { priority = LOW })
  h.send("PWR?\r", { priority = HIGH })
  Local.advance(200)
  T.eq("at the end of the wait", h.wrote(), { "EXITGUEST" })
  h.session:feed(EXITED)
  h.session:request("TOV GET GPIO 1 LEVEL", { priority = LOW })
  h.session:feed("\r\n" .. PROMPT)
  Local.advance(400)
  T.eq("the poll that waited goes first", h.wrote(), { "\r", "TOV GET STATUS\r" })
  h.session:feed("TOV GET STATUS\r\nstatus\r\n\r\n" .. PROMPT)
  T.eq("but a command asked after the stay ended waits by its priority", h.wrote(), { ENTRY .. "\r" })

  h = ready()
  enter(h, "PWR?\r", { waitMs = 200 })
  h.wrote()
  h.session:request("TOV GET STATUS", { priority = LOW })
  h.send("PWR?\r", { priority = HIGH })
  Local.advance(200)
  h.session:feed(EXITED)
  h.session:request(ROUTE, { priority = URGENT })
  h.session:feed("\r\n" .. PROMPT)
  Local.advance(400)
  T.eq("and a route asked meanwhile still goes ahead of it", h.wrote(), { "EXITGUEST", "\r", ROUTE .. "\r" })

  h = ready()
  enter(h, "PWR?\r", { waitMs = 200 })
  h.wrote()
  h.send("PWR?\r", { id = 4, priority = HIGH })
  for id = 1, 8 do
    h.session:request(string.format("TOV GET DEC %03d STATUS", id), { priority = LOW })
  end
  Local.advance(200)
  leave(h)
  local sent = { h.wrote()[3] }
  for _ = 1, 7 do
    h.session:feed(sent[#sent] .. "\n[SUCCESS]Status.\r\n\r\n" .. PROMPT)
    sent[#sent + 1] = h.wrote()[1]
  end
  T.eq("eight commands that waited through a stay go first", sent[8], "TOV GET DEC 008 STATUS\r")
  h.session:request(ROUTE, { priority = URGENT })
  h.session:feed(sent[8] .. "\n[SUCCESS]Status.\r\n\r\n" .. PROMPT)
  T.eq(
    "and do not count against the send they held back, so a route still goes ahead of it",
    h.wrote(),
    { ROUTE .. "\r" }
  )
end

T.section("Output still arriving behind the entry holds the wait")
do
  local h = ready()
  local result = h.send("PWR\r")
  h.session:feed(ENTRY .. "\r\n")
  Local.advance(250)
  h.session:feed("TOV GET STATUS\r\n")
  Local.advance(250)
  T.eq("another client's output restarts the quiet", h.wrote(), { ENTRY .. "\r" })
  h.session:feed("[ERROR]Connect to decoder 003 guest port 6752 failed.\r\n\r\n" .. PROMPT)
  Local.advance(1000)
  T.eq(
    "so a refusal behind it is still a refusal",
    result.err.message,
    "Connect to decoder 003 guest port 6752 failed."
  )
end

T.section("Another client's EXITGUEST ends the stay")
do
  local h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  local output = logged(function()
    h.session:feed("PWR=ON\r" .. EXITED)
  end)
  T.eq("what the port sent before it is delivered, the verdict is not", h.received, { "PWR=ON\r" })
  T.eq("no EXITGUEST from this session, only a CR", h.wrote(), { "\r" })
  T.contains("and the log says so", output, "Another client of the controller ended guest mode")
  h.session:feed("\r\n" .. PROMPT)
  Local.advance(400)
  T.eq("ready again", h.session:isReady(), true)
  Local.advance(5000)
  T.eq("and nothing more is written", h.wrote(), {})
end

T.section("No verdict on EXITGUEST")
do
  local h = ready()
  enter(h, "PWR?\r", { waitMs = 500 })
  Local.advance(500)
  T.eq("EXITGUEST at the end of the wait", h.wrote(), { ENTRY .. "\r", "PWR?\r", "EXITGUEST" })
  local output = logged(function()
    Local.advance(1000)
  end)
  T.contains("a second with no verdict is reported", output, "did not answer EXITGUEST")
  T.eq("and the session synchronizes again, with a CR", h.wrote(), { "\r" })
  h.session:feed("\r\n" .. PROMPT)
  Local.advance(400)
  T.eq("ready on its prompt", h.session:isReady(), true)
end

T.section("The connection lost in guest mode")
do
  local h = ready()
  enter(h, "PWR?\r")
  local queued = h.send("PWR?\r", { id = 4 })
  h.session:close("Connection closed by the controller")
  T.eq("fails what was waiting", queued.err, "Connection closed by the controller")
  Local.advance(5000)
  T.eq("and leaves no timer behind", h.wrote(), { ENTRY .. "\r", "PWR?\r" })
  h.session:releaseGuest()
  T.eq("a closed session writes no EXITGUEST", h.wrote(), {})
  h.session:open()
  h.session:feed(BANNER)
  Local.advance(300)
  h.session:feed("\r\n" .. PROMPT)
  Local.advance(400)
  h.wrote()
  h.send("PWR?\r")
  T.eq("on the next connection a send enters guest mode again", h.wrote(), { ENTRY .. "\r" })

  h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  h.session:releaseGuest()
  T.eq("an open stay is left with EXITGUEST on a stop", h.wrote(), { "EXITGUEST" })

  h = ready()
  h.send("PWR?\r")
  h.session:feed(ENTRY .. "\r\n")
  Local.advance(100)
  h.wrote()
  h.session:releaseGuest()
  T.eq("so is an entry still waiting for its quiet, which may have been taken", h.wrote(), { "EXITGUEST" })
  h = ready()
  h.session:releaseGuest()
  T.eq("with no stay, nothing is written", h.wrote(), {})
  h = ready()
  enter(h, "PWR?\r", { waitMs = 200 })
  Local.advance(200)
  T.eq("leaving", h.wrote(), { ENTRY .. "\r", "PWR?\r", "EXITGUEST" })
  h.session:releaseGuest()
  T.eq("a stop before the verdict writes no second EXITGUEST", h.wrote(), {})
end

T.section("A controller that answers slowly is given longer to refuse")
do
  local h = ready()
  h.session:request("TOV GET GPIO 1 LEVEL")
  Local.advance(600)
  h.session:feed("TOV GET GPIO 1 LEVEL\r\n[SUCCESS]Get GPIO 01 real input level 1.\r\n\r\n" .. PROMPT)
  h.wrote()
  local result = h.send("PWR\r")
  h.session:feed(ENTRY .. "\r\n")
  Local.advance(650)
  T.eq("its last answer took 600 ms, so 650 ms of quiet is not yet guest mode", h.wrote(), { ENTRY .. "\r" })
  h.session:feed("[ERROR]Connect to decoder 003 guest port 6752 failed.\r\n\r\n" .. PROMPT)
  Local.advance(1000)
  T.eq("and its refusal is taken", result.err.message, "Connect to decoder 003 guest port 6752 failed.")
  T.eq("with nothing written", h.wrote(), {})
end

T.section("The command line's own output in a stay")
do
  local h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  h.session:feed("[SUCCESS]Set decoder 002 audio from encoder 001.\r\n\r\n" .. PROMPT .. "PWR=ON\r")
  T.eq("a late reply and its prompt are passed over, and what follows is the port's", h.received, { "PWR=ON\r" })
  T.eq("the stay goes on", h.wrote(), {})
  h.session:feed("\r\n" .. PROMPT .. "[ERROR]Command not found.\r\n\r\n" .. PROMPT)
  T.eq("a reply with nothing behind its prompt is not delivered", h.received, { "PWR=ON\r" })
  T.eq("and shows the command line was not in guest mode: a CR, no EXITGUEST", h.wrote(), { "\r" })

  h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  h.session:feed("\r\n" .. PROMPT)
  T.eq("the controller's own prompt alone on a line ends the stay too", h.wrote(), { "\r" })
  T.eq("and is not delivered", h.received, {})

  h = ready()
  enter(h, "PWR?\r")
  h.wrote()
  h.session:feed("ab[SUCCESS]Exit guest.\r\n\r\n" .. PROMPT)
  T.eq("another client's verdict behind the device's bytes on one line", h.received, { "ab" })
  T.eq("ends the stay with no EXITGUEST of this session's", h.wrote(), { "\r" })

  h = ready()
  enter(h, "PWR?\r", { waitMs = 200 })
  Local.advance(200)
  h.wrote()
  h.session:feed("\r\n" .. PROMPT .. "[SUCCESS]Set decoder 002 audio from encoder 001.\r\n\r\n" .. PROMPT .. "ok\r")
  h.session:feed(EXITED)
  T.eq("while leaving, what comes before the last reply's prompt is passed over", h.received, { "ok\r" })
end

T.section("An entry with no echo on a connection that echoes")
do
  local h = ready()
  local result = h.send("PWR?\r")
  Local.advance(1000)
  T.eq("is not taken for guest mode", h.wrote(), { ENTRY .. "\r" })
  Local.advance(4000)
  T.eq("and times out as a command does", result.err, "Timed out waiting for the controller")
  T.eq("into a resync", h.wrote(), { "\r" })
end

T.finish()
