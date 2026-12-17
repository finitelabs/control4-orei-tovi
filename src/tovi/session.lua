-- A command session with the ToVi controller over any byte transport.
--
-- The CLI has no request ids: the API reference says to keep one command in
-- flight, collect every line, and wait for the "X4UH-CB>" prompt before sending
-- the next. So the session owns a priority queue, sends one command at a time,
-- and treats the prompt (which arrives without a newline) as the end of the reply.
--
-- Three things can desynchronize prompt counting, and synchronizing handles them:
--  * The controller may print a banner and a prompt when the socket opens,
--    whatever state its command line is in.
--  * A reply that never completes (timeout) may still arrive late and would then
--    complete the next command.
--  * The command line may be in guest mode, the transparent pipe to an endpoint's
--    RS-232 port: it then executes nothing, and whatever is sent goes out of that
--    port. The controller has ONE command line, shared by every Telnet, SSH, and
--    RS-232 client, and guest mode outlives the connection that asked for it, so
--    any other client can leave it that way. (This session enters it only for
--    an exchange, below, and leaves it again itself.)
--
-- So before the first command, and again after any timeout, the session sends a
-- bare CR and waits for the prompt that answers it: a prompt with nothing in
-- front of it, or a second prompt behind other output, which neither a banner
-- nor a late reply looks like. Then it waits for the line to stay quiet for as
-- long as the controller took to answer, and discards everything up to that
-- point. On a new connection it sends no command until what the controller
-- prints on connect has arrived, so the CR is all that is owed an answer.
--
-- An X4UH-CB answers a bare CR with CR LF and a prompt within a tenth of a
-- second. Firmware that does not is asked for TOV GET STATUS instead: its status
-- block shows a command line that executes just as well.
--
-- EXITGUEST leaves guest mode, and must not reach a normal prompt: there the
-- controller closes the connection that sent it, as soon as a CR ends the line.
-- A command line in guest mode greets a new connection like any other and then
-- prints nothing, not even the echo of what is typed, and it answers the token
-- alone, with a verdict and no prompt. So on a connection that has been
-- greeted, a CR that draws nothing at all in the time it is given is followed
-- by EXITGUEST with no terminator. Where there was no greeting, or the CR drew
-- something that is not a prompt, it is written only after two rounds of CR and
-- status request, and then one more CR, have drawn nothing that looks like a
-- command line. Either way it is written once per connection, never on a
-- connection the session has been ready on, and the CR that ends its line
-- follows a second later, or at once behind a verdict.
--
-- A connection that closes within seconds of it rules it out until the
-- controller has answered a command, ten minutes have passed, or the driver is
-- pointed at a different controller. And once it has been written, it is not
-- written on one unanswered CR again for ten minutes, whatever is answered on
-- other connections meanwhile: only the connection it was written on can show
-- that the guess was right, by a verdict for the token alone and then a reply
-- that opens with the echo of its command. That ends the ten minutes its own
-- token started and no others: where ten minutes were already running when it
-- was written, from an earlier token or a connection that closed on one, they
-- start again and run out. A connection that closes on it starts them again
-- too. A verdict is the first thing said behind the token: one behind the echo
-- of another command is another client's reply.
--
-- A greeting can be cut in two by the wait for it, its prompt arriving behind
-- the CR. It is read as one greeting, not as that CR's answer.
--
-- The controller echoes what is typed, and sends every connection the output
-- of every other connection's commands. So once a connection has been seen to
-- echo a line the session typed, a reply is the output that opens with the echo
-- of the command in flight and runs to the next prompt, and output that opens
-- with anything else is passed over. Until then the first output to reach a
-- prompt is the reply, as on a transport that echoes nothing. Only output that
-- arrives while a command is in flight can show that: another client may type
-- the very line this session typed.
--
-- An exchange sends bytes out of an endpoint's RS-232 port and hands back what
-- the port sends meanwhile, the one way a controller returns it. It waits in the
-- queue like a command, and its command is the entry, TOV SET ... GUEST, which
-- prints only its echo: 300 ms of quiet behind the echo, with no prompt, is
-- guest mode, and an [ERROR] and a prompt is a refusal. Everything that arrives
-- in guest mode goes to the exchange's receiver. Sends for the same port join
-- the stay while nothing else waits, and the stay ends the reply wait after the
-- last write, or once the device has answered and gone quiet while other work
-- waits. While urgent work such as a route waits, a device that has not
-- answered gets GUEST_SILENT_MS. It ends as the connect does: EXITGUEST alone,
-- its verdict, then a bare CR and the prompt. The commands that waited through
-- a stay run before the next stay begins, so a device driver that keeps sending
-- cannot hold them off. Bytes that hold EXITGUEST are refused before anything is
-- written, since the controller would leave guest mode at it and run the rest.
--
-- The transport is injected (write function + feed()), so the same session runs
-- over a Control4 TCP client, the controller's rear RS-232 port, or a test fake.

local deferred = require("deferred")
local log = require("lib.logging")
local Protocol = require("tovi.protocol")

require("lib.utils")
require("drivers-common-public.global.timer")

--#ifdef DRIVERCENTRAL
local diagnostics = require("lib.diagnostics")
--#endif

--- How long the line must stay quiet after the transport connects before the
--- session writes anything, so the controller's greeting is not taken for an answer.
local GREETING_QUIET_MS = 300

--- The longest the session waits for that quiet.
local GREETING_MAX_MS = 2 * ONE_SECOND

--- Waiting for the prompt that answers a bare CR. With the quiet period that
--- would follow it, an unanswered CR is given 5.3 s.
local PROMPT_TIMEOUT_MS = 5 * ONE_SECOND

--- Waiting for the status block when the CR went unanswered: as long as the
--- driver gives a status poll. With the quiet period that would follow it, an
--- unanswered status request is given 20 s.
local PROBE_TIMEOUT_MS = 15 * ONE_SECOND

--- Waiting for the controller's verdict on EXITGUEST, once the CR that ends its
--- line is out, before going on without one. Also how soon after either write a
--- closed connection is blamed on it.
local EXIT_ANSWER_MS = 5 * ONE_SECOND

--- Waiting for the verdict a command line in guest mode gives EXITGUEST alone,
--- before the CR that ends its line goes out behind it.
local EXIT_VERDICT_MS = ONE_SECOND

--- How long a connection that closed on EXITGUEST rules it out, unless a command
--- is answered sooner. Asking again then costs at most a connection that was
--- not working.
local EXIT_REFUSED_MS = 10 * ONE_MINUTE

--- How long the line must stay quiet after the answer that ends synchronizing
--- before the session is ready. Whatever the controller still owes must land
--- inside it, so a controller that was slow to answer gets that much longer.
local SYNC_SETTLE_MS = 300

--- The same after a status block. A status request that timed out earlier may
--- have been answered late by the block just seen, with the block that was
--- asked for still to come, and one status block looks like another.
local PROBE_SETTLE_MS = 5 * ONE_SECOND

--- How much of what the controller sent before the session was first ready is
--- kept, to report if the connection then closes.
local RECEIVED_KEEP = 80

--- Sync attempts before the session reports the controller unresponsive. Each is
--- a CR and then a status request, about 25 s when neither is answered.
local MAX_SYNC_ATTEMPTS = 3

--- How many of those must draw nothing before the next one, after its CR has
--- drawn nothing either, goes on to EXITGUEST. A controller that is only slow to
--- wake gets the second attempt, and the third one's CR, to answer.
local SILENT_BEFORE_EXIT = 2

--- Why the session gave up synchronizing.
local NOT_ANSWERING = "The controller is not answering commands"

--- Default reply timeout for a command.
local DEFAULT_TIMEOUT_MS = 5 * ONE_SECOND

--- A command that waits in the queue or for its reply this long is logged at Debug.
local SLOW_MS = 2 * ONE_SECOND

--- How many typed lines whose echo has not come back are remembered. Each reply
--- taken for another client's output before a connection was seen to echo puts
--- the replies one more line behind what was typed.
local OWED_KEEP = 16

--- Consecutive command timeouts before the session reports the controller unresponsive.
local MAX_CONSECUTIVE_TIMEOUTS = 3

--- Queue bound; a status poll can always be re-issued, so overflow drops the
--- oldest low-priority command first.
local MAX_QUEUE = 256

--- A receive buffer larger than this without a prompt is garbage; drop it.
local MAX_BUFFER = 256 * 1024

--- How long the line must stay quiet after TOV SET ... GUEST before guest mode is
--- taken as entered. A refusal comes with its prompt within a tenth of a second;
--- an entry prints only the echo. A controller that has been slower to answer
--- gets its last answer's time and GUEST_ENTER_MARGIN_MS instead.
local GUEST_ENTER_QUIET_MS = 300
local GUEST_ENTER_MARGIN_MS = 100

--- Listening for a device's answer after each write in guest mode, unless the
--- caller says otherwise.
local GUEST_WAIT_MS = ONE_SECOND

--- How long a device that has answered must then stay quiet before a stay in
--- guest mode ends early for other work that is waiting.
local GUEST_ANSWER_QUIET_MS = 200

--- How long a device that has not answered is listened to after a write before
--- a stay in guest mode ends early for urgent work, such as a route, that is
--- waiting. Devices on a decoder's port have answered in 45 to 70 ms; a reply
--- later than this is lost while a route waits.
local GUEST_SILENT_MS = 300

--- How long a device gets to object to the line that EXITGUEST left unfinished,
--- before the bytes meant for it go out.
local GUEST_LINE_END_MS = 250

--- How much of what arrived in a stay is kept, to find a verdict or a reply split across reads.
local GUEST_RECENT_KEEP = 512

--- Why bytes were not sent in guest mode: they hold EXITGUEST, which would end it
--- and have what follows run as commands.
local GUEST_EXIT_IN_DATA = "The bytes hold EXITGUEST"

--- Why an entry was answered with a prompt and no [ERROR].
local GUEST_NOT_ENTERED = "The controller did not enter guest mode"

--- URGENT is for what a person waits on at a decoder: routes, its output, mute and
--- display power. It goes ahead of HIGH, which device pass-through uses: a serial
--- send holds the command line for a second or more, and a device driver can keep
--- several queued.
--- How many urgent commands queued after a pass-through command may go ahead of
--- it before it goes next: more than a room selection sends, so a source change
--- goes ahead whole, but routing many decoders cannot hold IR and serial off.
local URGENT_AHEAD = 8

--- @enum SessionPriority
local Priority = {
  URGENT = 1,
  HIGH = 2,
  NORMAL = 3,
  LOW = 4,
}

--- @class SessionRequest
--- @field command string The command text, without the CR terminator.
--- @field priority SessionPriority The queue priority.
--- @field key string|nil Coalescing key; a newer request with the same key replaces a queued one.
--- @field timeoutMs integer Reply timeout.
--- @field slow boolean|nil Answered once the command has run, so the answer's time is not the line's latency.
--- @field waiters Deferred[] Deferreds settled with the reply.
--- @field queuedMs number|nil When it was queued.
--- @field sentMs number|nil When it was written.
--- @field exchange SessionExchange|nil For bytes sent in guest mode: the command is the entry.
--- @field stayWaited boolean|nil Whether it waited through a stay in guest mode, so no stay begins before it is sent.
--- @field overtaken integer|nil How many urgent commands queued after it have been sent while it waited.

--- @class SessionExchange
--- @field kind EndpointKind The endpoint kind.
--- @field id integer The endpoint id.
--- @field bytes string What goes out of the port.
--- @field deliver fun(bytes: string) Takes what the port receives.
--- @field waitMs integer How long to listen after the write.

--- A stay in guest mode this session asked for, from the entry to the verdict on EXITGUEST.
--- @class SessionGuest
--- @field kind EndpointKind The endpoint kind.
--- @field id integer The endpoint id.
--- @field phase string "enter" (the entry is in flight), "line" (ending a line the last stay left), "open" (in guest
--- mode), or "leave" (EXITGUEST written).
--- @field request SessionRequest The exchange that entered it. It stays in flight until its bytes are written.
--- @field deliver fun(bytes: string) Takes what the port receives.
--- @field waitMs integer How long to listen after the last write.
--- @field written string The end of what was written in this stay, for EXITGUEST split across writes.
--- @field recent string The end of what was received in this stay, for a verdict or a reply split across reads.
--- @field answered boolean Whether the device has sent anything since the last write.
--- @field quiet boolean Whether it has been quiet since, for GUEST_ANSWER_QUIET_MS.
--- @field listened boolean Whether GUEST_SILENT_MS have passed since the last write.
--- @field leaving string What has arrived since EXITGUEST was written.

--- Why an exchange did not go out in guest mode where sending the bytes another
--- way is safe: the controller refused guest mode, or the bytes hold EXITGUEST.
--- @class SessionRefusal
--- @field refused boolean Always true.
--- @field message string Why.

--- @class SessionOptions
--- @field name string Name used for logs and timer ids.
--- @field write fun(data: string) Writes raw bytes to the transport.
--- @field onReady fun()|nil Called when the session first synchronizes after open().
--- @field onAnswered fun()|nil Called when the controller first answers a command after open().
--- @field onLost fun(reason: string)|nil Called when the controller stops answering.

--- @class Session
--- @field _name string Session name.
--- @field _write fun(data: string) Transport writer.
--- @field _onReady fun()|nil Ready callback.
--- @field _onAnswered fun()|nil First-answer callback.
--- @field _onLost fun(reason: string)|nil Lost callback.
--- @field _state string "closed", "syncing", "ready", or "guest" (in guest mode for an exchange).
--- @field _buffer string Raw received text not yet framed.
--- @field _queue SessionRequest[] Pending requests.
--- @field _inFlight SessionRequest|nil The request awaiting its reply.
--- @field _timeouts integer Consecutive command timeouts.
--- @field _syncAttempts integer Sync attempts since the last success.
--- @field _syncPhase string What the sync is waiting on: "greeting" (nothing written yet), "exit" (the
--- verdict on EXITGUEST, before and after the CR that ends its line), "prompt" (the bare CR's prompt), or
--- "probe" (the status block).
--- @field _syncExits boolean Whether the current sync attempt has written EXITGUEST.
--- @field _syncAnswer string|nil The controller's verdict on EXITGUEST in the current sync attempt.
--- @field _syncExitAlone boolean Whether that verdict came for EXITGUEST alone, before the CR that ends its line.
--- @field _syncStartMs number When the write now awaiting an answer went out.
--- @field _syncLatencyMs number The longest the controller took to answer in the current sync attempt.
--- @field _syncSawPrompt boolean Whether the current sync attempt's CR or status request has been answered.
--- @field _syncHeard boolean Whether the attempt's CR or status request drew output that shows a command
--- line without being the answer, or EXITGUEST drew a verdict.
--- @field _syncSilent boolean Whether nothing at all has been received since the sync's last bare CR.
--- @field _greeted boolean Whether the controller's greeting has arrived on this connection.
--- @field _greetingHead string What had arrived of a greeting still without its prompt when the first CR went out,
--- for the sync attempt that CR opened.
--- @field _silentAttempts integer Sync attempts in a row that drew nothing.
--- @field _exitTried boolean Whether EXITGUEST has been written on this connection.
--- @field _exitRecent boolean Whether EXITGUEST, or the CR that ends its line, was written in the last few seconds.
--- @field _exitRefused boolean Whether a connection closed just after EXITGUEST was written, in the last ten
--- minutes, and neither a command has been answered nor the refusal forgotten since.
--- @field _exitEarlyBarred boolean Whether, in the last ten minutes, EXITGUEST was written or a connection closed
--- on it, and neither the connection it was written on has borne it out nor the refusal been forgotten since.
--- Outlives connections.
--- @field _exitBarOwn boolean Whether those ten minutes were started by the EXITGUEST written on this connection,
--- none having been running when it was written.
--- @field _exitLineEnded boolean Whether EXITGUEST alone drew no verdict in the second it is given, and the CR that
--- ends its line has gone out.
--- @field _exitWrittenMs number When EXITGUEST was last written.
--- @field _openMs number When open() was called.
--- @field _received string The start of what the controller sent before the session was first ready.
--- @field _answered boolean Whether a command has been answered since open().
--- @field _warnedUnsolicited boolean Whether unsolicited output has been reported since open().
--- @field _echoes boolean Whether this connection has been seen to echo what the session types.
--- @field _echoProved boolean Whether a reply has opened with the echo of its own command on this connection.
--- @field _typed string|nil The line the session typed last on this connection: a command, or the answer to a question.
--- @field _typedEchoed boolean Whether output has opened with the echo of that line.
--- @field _typedAnswered boolean Whether output that did not open with its echo was taken for the reply to that line.
--- @field _owed { line: string, answered: boolean }[] The lines typed before it whose echo has not come back, newest
--- first, each with whether other output was taken for its reply.
--- @field _notedForeign boolean Whether output passed over while a command was in flight has been reported since
--- open().
--- @field _everReady boolean Whether onReady has been called since open().
--- @field _answerMs number How long the controller took to answer the last thing it answered on this connection, a slow command aside.
--- @field _prompt string|nil The controller's prompt, such as "X4UH-CB>", as its command line last printed it.
--- @field _guest SessionGuest|nil The stay in guest mode this session asked for, while it lasts.
--- @field _generation integer Bumped on open/close so stale timers can tell they are stale.
local Session = {}
Session.__index = Session

Session.Priority = Priority

--- What a command is rejected with when the controller does not answer it.
Session.TIMED_OUT = "Timed out waiting for the controller"
--- What a command is rejected with when too many are waiting.
Session.QUEUE_FULL = "Command queue is full"

--- Creates a new session. It starts closed; call open() once the transport connects.
--- @param opts SessionOptions The session options.
--- @return Session session A new session.
function Session:new(opts)
  local instance = setmetatable({}, self)
  instance._name = opts.name or "Session"
  instance._write = opts.write
  instance._onReady = opts.onReady
  instance._onAnswered = opts.onAnswered
  instance._onLost = opts.onLost
  instance._state = "closed"
  instance._buffer = ""
  instance._queue = {}
  instance._inFlight = nil
  instance._timeouts = 0
  instance._syncAttempts = 0
  instance._syncPhase = "greeting"
  instance._syncExits = false
  instance._syncAnswer = nil
  instance._syncExitAlone = false
  instance._syncStartMs = 0
  instance._syncLatencyMs = 0
  instance._syncSawPrompt = false
  instance._syncHeard = false
  instance._silentAttempts = 0
  instance._exitTried = false
  instance._exitRecent = false
  instance._exitRefused = false
  instance._exitEarlyBarred = false
  instance._exitBarOwn = false
  instance._exitLineEnded = false
  instance._greeted = false
  instance._greetingHead = ""
  instance._syncSilent = false
  instance._exitWrittenMs = 0
  instance._echoes = false
  instance._echoProved = false
  instance._typed = nil
  instance._typedEchoed = false
  instance._typedAnswered = false
  instance._owed = {}
  instance._notedForeign = false
  instance._openMs = 0
  instance._received = ""
  instance._answered = false
  instance._warnedUnsolicited = false
  instance._everReady = false
  instance._answerMs = 0
  instance._generation = 0
  return instance
end

--- @private
--- @param suffix string Timer purpose.
--- @return string id The timer id, unique to this session.
function Session:_timerId(suffix)
  return "ToviSession:" .. self._name .. ":" .. suffix
end

--- Whether the session is synchronized and accepting commands.
--- @return boolean ready True if ready.
function Session:isReady()
  return self._state == "ready"
end

--- Whether this session is entering, in, or leaving guest mode.
--- @return boolean guest True from the entry to the prompt after EXITGUEST.
function Session:inGuestMode()
  return self._guest ~= nil or self._state == "guest"
end

--- Whether the transport is attached (syncing, ready, or in guest mode).
--- @return boolean open True if open.
function Session:isOpen()
  return self._state ~= "closed"
end

--- Number of commands queued or in flight.
--- @return integer count The count.
function Session:pendingCount()
  return #self._queue + (self._inFlight and 1 or 0)
end

--- Attaches the session to a freshly connected transport and starts synchronizing
--- once the controller's greeting has arrived.
function Session:open()
  log:trace("Session(%s):open()", self._name)
  self._generation = self._generation + 1
  self._everReady = false
  self._answerMs = 0
  self._answered = false
  self._warnedUnsolicited = false
  self._timeouts = 0
  self._syncAttempts = 0
  self._silentAttempts = 0
  self._exitTried = false
  self._exitRecent = false
  self._greeted = false
  self._echoes = false
  self._echoProved = false
  self._typed = nil
  self._owed = {}
  self._notedForeign = false
  self._received = ""
  self._openMs = C4:GetTime()
  self._state = "syncing"
  self._buffer = ""
  self:_resetAttempt()
  self._syncPhase = "greeting"
  CancelTimer(self:_timerId("Settle"))
  CancelTimer(self:_timerId("ExitRecent"))
  self:_awaitGreeting()
end

--- Tells the session that its transport went down under it. Call it before close().
--- @return boolean blamed True when the close is put down to EXITGUEST, which only a
--- command line that is reading can have reacted to.
function Session:transportLost()
  if self._state == "closed" then
    return false
  end
  local blamed = self._exitRecent
  if blamed then
    self:_barEarlyExit()
  end
  if blamed and not self._exitRefused then
    self._exitRefused = true
    SetTimer(self:_timerId("ExitRefused"), EXIT_REFUSED_MS, function()
      self._exitRefused = false
    end)
    log:warn(
      "The connection closed within %d s of the controller being asked to leave guest mode (EXITGUEST); "
        .. "this driver will not ask again until the controller has answered a command",
      EXIT_ANSWER_MS / ONE_SECOND
    )
  end
  if not self._everReady then
    log:info(
      "The connection closed %.1f s after the controller accepted it, the controller having sent %s",
      self:_openSeconds(),
      self:_receivedText()
    )
  end
  return blamed
end

--- Forgets that a connection closed on EXITGUEST. For when what the session is
--- about to be attached to is a different controller, or a different way to it.
function Session:forgetRefusal()
  self._exitRefused = false
  CancelTimer(self:_timerId("ExitRefused"))
  self._exitEarlyBarred = false
  CancelTimer(self:_timerId("ExitEarly"))
end

--- Rules out EXITGUEST on one unanswered CR for ten minutes, whatever is answered meanwhile.
--- @private
function Session:_barEarlyExit()
  self._exitEarlyBarred = true
  SetTimer(self:_timerId("ExitEarly"), EXIT_REFUSED_MS, function()
    self._exitEarlyBarred = false
  end)
end

--- How long ago open() was called.
--- @private
--- @return number seconds The seconds.
function Session:_openSeconds()
  return math.max(0, C4:GetTime() - self._openMs) / ONE_SECOND
end

--- The start of what the controller sent before the session was first ready, for a log line.
--- @private
--- @return string text The text in quotes, or "nothing".
function Session:_receivedText()
  local received = self._received:gsub("%c+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  return received ~= "" and ("'" .. received .. "'") or "nothing"
end

--- Detaches the session from its transport and fails everything pending.
--- @param reason string|nil Why the session closed.
function Session:close(reason)
  log:trace("Session(%s):close(%s)", self._name, reason)
  if self._state == "closed" and self:pendingCount() == 0 then
    return
  end
  self._generation = self._generation + 1
  self._state = "closed"
  self._buffer = ""
  CancelTimer(self:_timerId("Sync"))
  CancelTimer(self:_timerId("Settle"))
  CancelTimer(self:_timerId("Timeout"))
  CancelTimer(self:_timerId("ExitRecent"))
  self._exitRecent = false
  self:_guestReset()
  local inFlight, queue = self._inFlight, self._queue
  self._inFlight, self._queue = nil, {}
  local message = reason or "Connection closed"
  if inFlight then
    self:_settle(inFlight, nil, message)
  end
  for _, request in ipairs(queue) do
    self:_settle(request, nil, message)
  end
end

--------------------------------------------------------------------------------
-- Requests and replies: the queue, framing what arrives, and timeouts
--------------------------------------------------------------------------------

--- Queues a command.
--- @param command string The command, without the CR terminator.
--- @param opts { priority: SessionPriority|nil, key: string|nil, timeoutMs: integer|nil, slow: boolean|nil }|nil Options.
--- @return Deferred result Resolves with the reply lines; rejects with an error string
--- (the [ERROR] text, a timeout, or a closed connection).
function Session:request(command, opts)
  opts = opts or {}
  local d = deferred.new()
  if self._state == "closed" then
    return d:reject("Not connected to the controller")
  end
  local key = opts.key
  if key then
    for i, queued in ipairs(self._queue) do
      if queued.key == key then
        -- Newest intent wins, and runs where the newest request would have, after everything queued before it:
        -- keys can overlap (decoder 0, signal ALL). Everyone waiting on the old one gets the new reply.
        log:trace("Session(%s): coalescing '%s' into queued '%s'", self._name, command, queued.command)
        queued.command = command
        queued.waiters[#queued.waiters + 1] = d
        table.remove(self._queue, i)
        self._queue[#self._queue + 1] = queued
        return d
      end
    end
  end
  return self:_enqueue({
    command = command,
    priority = opts.priority or Priority.NORMAL,
    key = key,
    timeoutMs = opts.timeoutMs or DEFAULT_TIMEOUT_MS,
    slow = opts.slow,
    waiters = { d },
  })
end

--- Queues a request, making room by dropping the oldest low-priority one when the queue is full.
--- @private
--- @param request SessionRequest The request, with its one waiter.
--- @return Deferred result That waiter.
function Session:_enqueue(request)
  local d = request.waiters[1]
  request.queuedMs = C4:GetTime()
  if #self._queue >= MAX_QUEUE then
    local dropIndex = nil
    for i, queued in ipairs(self._queue) do
      if queued.priority == Priority.LOW then
        dropIndex = i
        break
      end
    end
    if not dropIndex then
      log:warn("Controller command queue is full; dropping '%s'", request.command)
      return d:reject(Session.QUEUE_FULL)
    end
    local dropped = table.remove(self._queue, dropIndex)
    log:warn("Controller command queue is full; dropping '%s'", dropped.command)
    self:_settle(dropped, nil, Session.QUEUE_FULL)
  end
  self._queue[#self._queue + 1] = request
  self:_pump()
  return d
end

--- Sends bytes out of an endpoint's RS-232 port in guest mode, and hands what the
--- port receives meanwhile to `deliver`. It is queued like a command. Once the
--- controller has entered guest mode the bytes go out, behind a line end of their
--- own if they end a line (_guestEndLine), and so do bytes for the same port that
--- are queued then, or sent while nothing else waits. The stay ends `waitMs` after
--- the last write, or sooner once the device has answered and gone quiet while
--- other work waits, or once it has had GUEST_SILENT_MS to answer while urgent
--- work waits. Then EXITGUEST, alone, ends guest mode, and a bare CR and its
--- prompt bring the command line back. The commands waiting then run before the
--- next stay begins.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @param bytes string What goes out of the port.
--- @param opts { deliver: fun(bytes: string), waitMs: integer|nil, priority: SessionPriority|nil }
--- @return Deferred result Resolves once the bytes are written. Rejects with a SessionRefusal where they can safely
--- go another way, or with a timeout or a closed connection, after which they may or may not have gone out.
function Session:exchange(kind, id, bytes, opts)
  local d = deferred.new()
  if self._state == "closed" then
    return d:reject("Not connected to the controller")
  end
  if Protocol.hasGuestExit(bytes) then
    return d:reject(Session.refusal(GUEST_EXIT_IN_DATA))
  end
  local exchange =
    { kind = kind, id = id, bytes = bytes, deliver = opts.deliver, waitMs = opts.waitMs or GUEST_WAIT_MS }
  local guest = self._guest
  if guest and guest.phase == "open" and guest.kind == kind and guest.id == id and #self._queue == 0 then
    -- In guest mode for this port already, and nothing else waits for the line.
    local err = self:_guestWrite(exchange)
    if err then
      return d:reject(err)
    end
    return d:resolve({})
  end
  return self:_enqueue({
    command = Protocol.guestEnter(kind, id),
    priority = opts.priority or Priority.NORMAL,
    timeoutMs = DEFAULT_TIMEOUT_MS,
    waiters = { d },
    exchange = exchange,
  })
end

--- A reason an exchange did not go out in guest mode, where sending its bytes another way is safe.
--- @param message string Why.
--- @return SessionRefusal refusal The reason.
function Session.refusal(message)
  return { refused = true, message = message }
end

--- Writes EXITGUEST if this session may have the command line in guest mode, from
--- the entry on, so that a stop or a reconnect does not leave it there. Nothing
--- waits for the verdict, and the connection closes behind it: at a normal prompt
--- the token is only typed, and never ended with a CR. Leaving, it has gone out
--- already, and a second would only be typed.
function Session:releaseGuest()
  if self._state ~= "closed" and self._guest and self._guest.phase ~= "leave" then
    log:ultra("Session(%s) guest -> %s", self._name, Protocol.guestExit())
    pcall(self._write, Protocol.guestExit())
  end
end

--- Feeds received text (already stripped of transport framing such as Telnet).
--- @param text string The received text.
function Session:feed(text)
  if self._state == "closed" or IsEmpty(text) then
    return
  end
  if self._state == "guest" then
    -- What the port receives, NUL bytes and all.
    self:_guestFeed(text)
    return
  end
  if not self._everReady and #self._received < RECEIVED_KEEP then
    self._received = (self._received .. text):sub(1, RECEIVED_KEEP)
  end
  self._buffer = self._buffer .. text:gsub("%z", "")
  if #self._buffer > MAX_BUFFER then
    log:warn("Controller sent %d bytes without a prompt; discarding", #self._buffer)
    self._buffer = ""
    return
  end
  if self._state == "syncing" then
    -- Output that never reaches a prompt is not framed, so show it as it arrives.
    log:ultra("Session(%s) sync <~ %s", self._name, (text:gsub("\r", "<CR>"):gsub("\n", "<LF>")))
    self._syncSilent = false
    if self._syncPhase == "greeting" then
      -- The greeting is still arriving.
      self:_awaitGreeting()
    elseif self._syncSawPrompt then
      -- More data after the prompt: the line is not quiet yet.
      self:_armSettle()
    end
    if self._syncPhase == "exit" and self:_bareVerdict() then
      return
    end
  end
  if self._guest then
    -- The entry's answer is still arriving.
    self:_guestAwaitQuiet()
  end
  self:_checkComplete()
end

--- @param body string Text with LF line ends.
--- @return string[] lines Its lines.
local function splitLines(body)
  local lines = {}
  for line in (body .. "\n"):gmatch("(.-)\n") do
    lines[#lines + 1] = line
  end
  return lines
end

--- Whether output that ended in a prompt is the controller's greeting and nothing else.
--- @param lines string[] The output's lines, without the prompt that ended it.
--- @param prompts integer How many prompts ended it.
--- @return boolean alone True if it is.
local function isGreetingAlone(lines, prompts)
  if prompts ~= 1 or not Protocol.isGreeting(lines) then
    return false
  end
  for _, line in ipairs(lines) do
    if line:match("^%s*[%w%-]+>") then
      return false
    end
  end
  return true
end

--- Finds the earlier typed line a line of output is the echo of.
--- @private
--- @param line string The line of output.
--- @return table|nil owed That line's record in _owed, or nil.
function Session:_owedEcho(line)
  for _, owed in ipairs(self._owed) do
    if Protocol.isEchoOf(line, owed.line) then
      return owed
    end
  end
  return nil
end

--- Finds the earlier typed line that a line of output is, whole.
--- @private
--- @param said string The line of output, trimmed.
--- @return table|nil owed That line's record in _owed, or nil.
function Session:_owedWhole(said)
  for _, owed in ipairs(self._owed) do
    if owed.line:match("^%s*(.-)%s*$") == said then
      return owed
    end
  end
  return nil
end

--- Pairs output with the command in flight on a connection that echoes what is
--- typed: of the units of output that have reached their prompt, the reply is the
--- first that opens with the echo of what the session typed last.
--- @private
--- @return boolean handled False when the connection has not been seen to echo.
function Session:_checkUnits()
  if not self._typed or self._typed:match("^%s*$") then
    -- A blank line has no echo to look for.
    return false
  end
  local request = self._inFlight
  local typed = self._typed:match("^%s*(.-)%s*$")
  local bodies, rest = Protocol.frame(self._buffer, self._typed)
  local units, echoAt, owedBy = {}, {}, {}
  for index, body in ipairs(bodies) do
    local lines = splitLines(body)
    units[index] = lines
    for at, line in ipairs(lines) do
      if not line:match("^%s*$") then
        local said = line:match("^%s*(.-)%s*$")
        -- A line shorter than what was typed last passes for its echo cut
        -- short. Where it is all of an earlier line still owed its echo, that
        -- is what it is: the reply to that line, late.
        local earlier = #said < #typed and self:_owedWhole(said) or nil
        if not earlier and Protocol.isEchoOf(line, self._typed) then
          echoAt[index] = at
          self._typedEchoed = true
        else
          owedBy[index] = earlier or self:_owedEcho(line)
        end
        -- Another client may type the very line this session typed, so what
        -- arrives with no command in flight shows nothing.
        if request and (echoAt[index] or owedBy[index]) then
          self._echoes = true
        end
        break
      end
    end
  end
  if not self._echoes then
    return false
  end
  self._buffer = rest
  local mine = nil
  for index, lines in ipairs(units) do
    if request and not mine and echoAt[index] then
      -- Only the first: what follows it in this read was printed before the
      -- next command is written.
      mine = lines
      for _ = 1, echoAt[index] do
        table.remove(mine, 1)
      end
    elseif request then
      self:_notReply(lines, owedBy[index])
    else
      self:_unsolicited(lines)
    end
  end
  if mine then
    self._echoProved = true
    -- Last: a waiter may queue a command, or close or reopen the session.
    self:_reply(request, mine)
  end
  return true
end

--- Passes over output that arrived while a command was in flight and is not its reply.
--- @private
--- @param lines string[] The output's lines.
--- @param owed table|nil The record in _owed of the earlier typed line the output opens with the echo of.
function Session:_notReply(lines, owed)
  log:debug("Session(%s): not the reply to '%s', ignored: %s", self._name, self._typed, lines)
  if owed then
    for index, other in ipairs(self._owed) do
      if other == owed then
        table.remove(self._owed, index)
        break
      end
    end
    if owed.answered then
      log:warn(
        "The controller's reply to '%s' arrived after other output had been taken for it, so what this driver "
          .. "reported for that command was not its result. OREI's web page or another client is using the "
          .. "controller: its command line is shared",
        owed.line
      )
    end
    return
  end
  local text = table.concat(lines, " "):gsub("^%s+", ""):gsub("%s+$", "")
  if text ~= "" and not self._notedForeign then
    self._notedForeign = true
    log:info(
      "The controller printed output that is not the reply to this driver's command ('%s'); it is ignored. "
        .. "OREI's web page or another Telnet, SSH, or RS-232 client is using the controller: its command line is "
        .. "shared",
      text:sub(1, 80)
    )
  end
end

--- Reports output that arrived with no command in flight.
--- @private
--- @param lines string[] The output's lines.
function Session:_unsolicited(lines)
  log:debug("Unsolicited controller output: %s", lines)
  local text = table.concat(lines, " "):gsub("^%s+", ""):gsub("%s+$", "")
  if not self._warnedUnsolicited and text ~= "" then
    self._warnedUnsolicited = true
    log:warn(
      "The controller sent output this driver did not ask for ('%s'). A change made in OREI's web page does that. "
        .. "If another Telnet, SSH, or RS-232 client is using the controller, close it: its command line is shared",
      text:sub(1, 80)
    )
  end
end

--- @private
function Session:_checkComplete()
  if self._state == "ready" and self:_checkUnits() then
    return
  end
  local text = self._buffer:gsub("\r\n", "\n"):gsub("\r", "\n")
  local lastNewline = text:match(".*()\n")
  local tail = lastNewline and text:sub(lastNewline + 1) or text
  if not Protocol.isPrompt(tail) then
    return
  end
  self._prompt = tail:match("([%w%-]+>)")
  local body = lastNewline and text:sub(1, lastNewline - 1) or ""
  self._buffer = ""
  local lines = splitLines(body)
  if self._state == "syncing" then
    log:ultra("Session(%s) sync <- %s", self._name, lines)
    local _, prompts = tail:gsub("[%w%-]+>", "")
    -- A greeting the first CR went out in the middle of is read whole.
    local greeting = splitLines(self._greetingHead:gsub("\r\n", "\n"):gsub("\r", "\n") .. body)
    self._greetingHead = ""
    if Protocol.isGreeting(greeting) then
      self._greeted = true
    end
    if isGreetingAlone(greeting, prompts) then
      -- It is printed whatever state the command line is in, so alone it
      -- answers nothing and shows nothing.
      return
    end
    -- Whatever arrives before the session has written anything is the greeting.
    if self._syncPhase ~= "greeting" then
      self:_syncOutput(lines, prompts)
    end
    return
  end
  local request = self._inFlight
  if not request then
    self:_unsolicited(lines)
    return
  end
  self._typedAnswered = true
  self:_reply(request, lines)
end

--- Completes the request in flight with its reply, or answers the question the reply asks.
--- @private
--- @param request SessionRequest The request in flight.
--- @param lines string[] The reply's lines.
function Session:_reply(request, lines)
  -- Drop an echo of the command if the server echoes input.
  while #lines > 0 and (lines[1]:match("^%s*$") or lines[1]:gsub("^%s+", ""):gsub("%s+$", "") == request.command) do
    table.remove(lines, 1)
  end
  log:ultra("Session(%s) <- %s", self._name, lines)
  if Protocol.isResetQuestion(lines) then
    -- Any answer but "Yes" cancels; the cancel reply then completes this request.
    log:warn("Controller asked to confirm a reset after '%s'; declining", request.command)
    self._buffer = ""
    self:_send("No")
    return
  end
  CancelTimer(self:_timerId("Timeout"))
  self._inFlight = nil
  self._timeouts = 0
  if not request.slow then
    self._answerMs = math.max(0, math.min(C4:GetTime() - (request.sentMs or C4:GetTime()), PROBE_TIMEOUT_MS))
  end
  if request.exchange then
    -- A prompt: the controller is at its command line, not in guest mode.
    self:_guestReset()
  end
  if not self._answered then
    self._answered = true
    -- A controller that answers commands can be asked to leave guest mode again.
    self._exitRefused = false
    if self._syncExitAlone and self._exitBarOwn and self._echoProved then
      -- It answered EXITGUEST alone, and this reply opened with the echo of its
      -- command, so it is this session's: the command line was in guest mode.
      self._exitEarlyBarred = false
    end
    if self._onAnswered then
      local ok, err = pcall(self._onAnswered)
      if not ok then
        log:error("Session answered handler failed: %s", err)
        --#ifdef DRIVERCENTRAL
        diagnostics:captureError(tostring(err), nil, "ToviSession.OnAnswered")
        --#endif
      end
    end
  end
  local err = Protocol.responseError(lines)
  if request.exchange then
    self:_settle(request, nil, Session.refusal(err or GUEST_NOT_ENTERED))
  elseif err then
    self:_settle(request, nil, err)
  else
    self:_settle(request, lines, nil)
  end
  self:_pump()
end

--- @private
--- @param request SessionRequest The request.
--- @param lines string[]|nil The reply lines on success.
--- @param err string|nil The error on failure.
function Session:_settle(request, lines, err)
  if request.sentMs then
    local waited = request.sentMs - (request.queuedMs or request.sentMs)
    local took = C4:GetTime() - request.sentMs
    if waited >= SLOW_MS or took >= SLOW_MS then
      log:debug(
        "Slow controller command '%s': %.1f s in the queue, %.1f s in flight",
        request.command:sub(1, 80),
        waited / ONE_SECOND,
        took / ONE_SECOND
      )
    end
  end
  for _, waiter in ipairs(request.waiters) do
    if err then
      waiter:reject(err)
    else
      waiter:resolve(lines)
    end
  end
end

--- @private
--- @param data string The command text without terminator.
function Session:_send(data)
  log:ultra("Session(%s) -> %s", self._name, data)
  if self._typed and not self._typedEchoed then
    table.insert(self._owed, 1, { line = self._typed, answered = self._typedAnswered })
    self._owed[OWED_KEEP + 1] = nil
  end
  self._typed, self._typedEchoed, self._typedAnswered = data, false, false
  self:_writeOrLose(data .. "\r")
end

--- Writes to the transport. A write that raises is reported and ends the session.
--- @private
--- @param data string The bytes.
--- @return boolean written False when the session is lost.
function Session:_writeOrLose(data)
  local ok, err = pcall(self._write, data)
  if not ok then
    log:error("Failed to write to the controller: %s", err)
    --#ifdef DRIVERCENTRAL
    diagnostics:captureError(tostring(err), nil, "ToviSession.Write")
    --#endif
    self:_lost("Write failed")
  end
  return ok
end

--- @private
function Session:_pump()
  if self._state == "guest" then
    self:_guestCheckLeave()
    return
  end
  if self._state ~= "ready" or self._inFlight or #self._queue == 0 then
    return
  end
  local stayHeld = false
  for _, queued in ipairs(self._queue) do
    if queued.stayWaited then
      stayHeld = true
      break
    end
  end
  -- Only commands carry stayWaited, so while one waits there is a command to send.
  local nextIndex, nextPriority = nil, nil
  for i, queued in ipairs(self._queue) do
    local priority = queued.priority
    if priority == Priority.HIGH and (queued.overtaken or 0) >= URGENT_AHEAD then
      priority = Priority.URGENT
    end
    if not (stayHeld and queued.exchange) and (not nextPriority or priority < nextPriority) then
      nextIndex, nextPriority = i, priority
    end
  end
  if self._queue[nextIndex].priority == Priority.URGENT then
    for i = 1, nextIndex - 1 do
      local queued = self._queue[i]
      if queued.priority == Priority.HIGH then
        queued.overtaken = (queued.overtaken or 0) + 1
      end
    end
  end
  local request = table.remove(self._queue, nextIndex)
  self._inFlight = request
  self._buffer = ""
  request.sentMs = C4:GetTime()
  local generation = self._generation
  SetTimer(self:_timerId("Timeout"), request.timeoutMs, function()
    if generation ~= self._generation or self._inFlight ~= request then
      return
    end
    self:_onTimeout(request)
  end)
  if request.exchange then
    local exchange = request.exchange
    self._guest = {
      kind = exchange.kind,
      id = exchange.id,
      phase = "enter",
      request = request,
      deliver = exchange.deliver,
      waitMs = exchange.waitMs,
      written = "",
      recent = "",
      answered = false,
      quiet = false,
      listened = false,
      leaving = "",
    }
    self:_guestAwaitQuiet()
  end
  self:_send(request.command)
end

--- @private
--- @param request SessionRequest The request that timed out.
function Session:_onTimeout(request)
  self._inFlight = nil
  -- An entry that drew no answer may have entered guest mode, or not: the resync
  -- finds out, and a command line left there is cleared on the next connection.
  self:_guestReset()
  -- Not ready any more: a waiter that queues its next command from its failure
  -- handler must not get it sent ahead of the resync.
  self._state = "syncing"
  self._timeouts = self._timeouts + 1
  -- The echo of an earlier line may have been another client typing the same.
  -- Until a reply has opened with the echo of its own command, a command that
  -- draws no such reply shows that it was.
  self._echoes = self._echoProved
  log:warn("Controller did not answer '%s' (%d in a row)", request.command:sub(1, 80), self._timeouts)
  local generation = self._generation
  self:_settle(request, nil, Session.TIMED_OUT)
  if generation ~= self._generation then
    -- A waiter closed or reopened the session.
    return
  end
  if self._timeouts >= MAX_CONSECUTIVE_TIMEOUTS then
    self:_lost("Controller stopped responding")
    return
  end
  -- A late reply would complete the next command; re-synchronize first.
  self._syncAttempts = 0
  self:_startSync()
end

--------------------------------------------------------------------------------
-- Guest mode: bytes to an endpoint's RS-232 port, and what it sends back
--------------------------------------------------------------------------------

--- Finds the verdict on EXITGUEST in what arrived. No device sends it, so it is
--- the verdict wherever it is, even behind a device's bytes on the same line.
--- @param text string What arrived.
--- @return integer|nil cut Where what came in front of it ends, without the line break before it.
local function findGuestExited(text)
  local start = text:find(Protocol.GUEST_EXITED, 1, true)
  if not start then
    return nil
  end
  local cut = start - 1
  if text:sub(cut, cut) == "\n" then
    cut = cut - 1
  end
  if text:sub(cut, cut) == "\r" then
    cut = cut - 1
  end
  return cut
end

--- Where the command line's own output ends in what arrived in a stay: behind
--- the last prompt that starts a line after a verdict or a block's rule, or that
--- is the controller's own prompt on a line of its own. A command line in guest
--- mode prints none of them, so what is in front of it is a late reply, and only
--- what follows it can have come from the port.
--- @param text string What arrived.
--- @param prompt string|nil The controller's prompt, as the command line has printed it.
--- @return integer|nil cut The position of the last character of that prompt.
local function commandLineEnd(text, prompt)
  local cut, output, at = nil, false, 1
  while true do
    local lineEnd = text:find("[\r\n]", at)
    local line = text:sub(at, (lineEnd or #text + 1) - 1)
    -- A prompt has no line break behind it, so what follows it shares its line.
    local offset, behind = 0, output
    while true do
      local _, finish, word = line:find("^[ \t]*([%w%-]+>) ?", offset + 1)
      if not finish then
        break
      end
      if behind or (at > 1 and word == prompt and not line:find("%S", finish + 1)) then
        cut = at + finish - 1
      end
      offset = finish
    end
    if offset > 0 then
      output = false
    end
    local said = line:sub(offset + 1)
    if said:match("^%s*%[ERROR%]") or said:match("^%s*%[SUCCESS%]") or said:match("^%s*====+%s*$") then
      output = true
    end
    if not lineEnd then
      return cut
    end
    at = lineEnd + 1
  end
end

--- (Re)starts the wait for the line to go quiet behind the entry.
--- @private
function Session:_guestAwaitQuiet()
  local guest = self._guest
  if not guest or guest.phase ~= "enter" then
    return
  end
  local generation = self._generation
  local quiet = math.max(GUEST_ENTER_QUIET_MS, self._answerMs + GUEST_ENTER_MARGIN_MS)
  -- Inside the entry's own timeout, which then resynchronizes instead.
  quiet = math.min(quiet, guest.request.timeoutMs - GUEST_ENTER_MARGIN_MS)
  SetTimer(self:_timerId("Guest"), quiet, function()
    if generation == self._generation and self._guest == guest and self._inFlight == guest.request then
      self:_guestEntered()
    end
  end)
end

--- The line went quiet behind the entry with no prompt: the command line is in
--- guest mode.
--- @private
function Session:_guestEntered()
  local guest = self._guest
  local request = guest.request
  -- What follows the entry's echo came from the port.
  local rest = nil
  local at = 1
  while true do
    local newline = self._buffer:find("\n", at, true)
    if not newline then
      break
    end
    if Protocol.isEchoOf((self._buffer:sub(at, newline - 1):gsub("\r+$", "")), request.command) then
      rest = self._buffer:sub(newline + 1)
      break
    end
    at = newline + 1
  end
  if not rest then
    if self._echoes then
      -- A connection that echoes owes the entry its echo first.
      self:_guestAwaitQuiet()
      return
    end
    rest = self._buffer
  end
  CancelTimer(self:_timerId("Timeout"))
  self._timeouts = 0
  self._state = "guest"
  self._buffer = ""
  guest.phase = "open"
  log:debug("Session(%s) in guest mode for %s %s", self._name, guest.kind, Protocol.formatId(guest.id))
  if rest ~= "" then
    self:_guestReceive(rest)
  end
  if self._guest ~= guest then
    return
  end
  local lineEnd = request.exchange.bytes:match("\r\n$") or request.exchange.bytes:match("[\r\n]$")
  if lineEnd then
    self:_guestEndLine(lineEnd)
  else
    self:_guestBegin()
  end
end

--- The EXITGUEST that ended the last stay came out of the port too, and a device that
--- reads lines still holds it in front of what it reads next. Ends that line, and
--- passes over what the device says to it.
--- @private
--- @param lineEnd string How the device's lines end.
function Session:_guestEndLine(lineEnd)
  local guest = self._guest
  guest.phase = "line"
  log:ultra("Session(%s) guest -> %s", self._name, Protocol.toHexBytes(lineEnd))
  if not self:_writeOrLose(lineEnd) then
    return
  end
  local generation = self._generation
  SetTimer(self:_timerId("Guest"), GUEST_LINE_END_MS, function()
    if generation == self._generation and self._guest == guest and guest.phase == "line" then
      guest.phase = "open"
      self:_guestBegin()
    end
  end)
end

--- Writes the bytes that asked for guest mode, and those queued for the port.
--- @private
function Session:_guestBegin()
  local request = self._guest.request
  self._inFlight = nil
  local err = self:_guestWrite(request.exchange)
  self:_settle(request, not err and {} or nil, err)
  self:_guestTakeQueued()
end

--- Writes the bytes of every queued exchange for the port the session is in guest mode for, in the order queued.
--- @private
function Session:_guestTakeQueued()
  local guest = self._guest
  local index = 1
  while self._guest == guest and guest.phase == "open" and index <= #self._queue do
    local queued = self._queue[index]
    local exchange = queued.exchange
    if exchange and exchange.kind == guest.kind and exchange.id == guest.id then
      table.remove(self._queue, index)
      local err = self:_guestWrite(exchange)
      self:_settle(queued, not err and {} or nil, err)
    else
      index = index + 1
    end
  end
end

--- Writes an exchange's bytes out of the port, and listens for its wait.
--- @private
--- @param exchange SessionExchange The exchange.
--- @return string|SessionRefusal|nil err Why they were not written.
function Session:_guestWrite(exchange)
  local guest = self._guest
  -- The controller finds EXITGUEST across writes, so the end of the last one counts.
  if Protocol.hasGuestExit(guest.written .. exchange.bytes) then
    return Session.refusal(GUEST_EXIT_IN_DATA)
  end
  guest.written = (guest.written .. exchange.bytes):sub(1 - #Protocol.guestExit())
  guest.deliver = exchange.deliver
  guest.waitMs = exchange.waitMs
  guest.answered = false
  guest.quiet = false
  guest.listened = false
  log:ultra("Session(%s) guest -> %s", self._name, Protocol.toHexBytes(exchange.bytes))
  if not self:_writeOrLose(exchange.bytes) then
    return "Write failed"
  end
  local generation = self._generation
  SetTimer(self:_timerId("GuestWait"), guest.waitMs, function()
    if generation == self._generation and self._guest == guest and guest.phase == "open" then
      self:_guestLeave()
    end
  end)
  SetTimer(self:_timerId("GuestSilent"), GUEST_SILENT_MS, function()
    if generation == self._generation and self._guest == guest and guest.phase == "open" then
      guest.listened = true
      self:_guestCheckLeave()
    end
  end)
  return nil
end

--- Takes what arrives while the session is in guest mode.
--- @private
--- @param text string What arrived.
function Session:_guestFeed(text)
  local guest = self._guest
  if guest.phase ~= "leave" then
    self:_guestReceive(text)
    return
  end
  -- Leaving: what the port sent before the verdict is still the device's.
  guest.leaving = guest.leaving .. text
  local cut = findGuestExited(guest.leaving)
  if not cut then
    return
  end
  local before = guest.leaving:sub(1, cut)
  local replied = commandLineEnd(before, self._prompt)
  if replied then
    before = before:sub(replied + 1)
  end
  if before ~= "" then
    self:_guestDeliver(before)
  end
  log:debug("Session(%s) left guest mode for %s %s", self._name, guest.kind, Protocol.formatId(guest.id))
  self:_guestEnded()
end

--- Hands what the port sent to the exchange's receiver, and notes that the device answered.
--- @private
--- @param text string What arrived.
function Session:_guestReceive(text)
  local guest = self._guest
  local seen = guest.recent .. text
  local cut = findGuestExited(seen)
  if cut then
    -- Another client's EXITGUEST: guest mode is over, and every connection is told.
    if cut > #guest.recent then
      self:_guestDeliver(seen:sub(#guest.recent + 1, cut))
    end
    log:info(
      "Another client of the controller ended guest mode (EXITGUEST) while this driver was using it for %s %s",
      guest.kind,
      Protocol.formatId(guest.id)
    )
    self:_guestEnded()
    return
  end
  local replied = commandLineEnd(seen, self._prompt)
  if replied then
    -- A reply, late, from a controller slower than it had been: passed over.
    local rest = seen:sub(replied + 1)
    log:debug("Session(%s) passed over a reply from the command line in guest mode", self._name)
    if not rest:find("%S") then
      -- Nothing behind its prompt: the command line is not in guest mode.
      log:warn(
        "The controller answered at its prompt during a serial send to %s %s, so it was not in guest mode; "
          .. "checking its command line",
        guest.kind,
        Protocol.formatId(guest.id)
      )
      self:_guestEnded()
      return
    end
    text = seen:sub(math.max(replied, #guest.recent) + 1)
    seen = rest
  end
  guest.recent = seen:sub(-GUEST_RECENT_KEEP)
  guest.answered = true
  guest.quiet = false
  local generation = self._generation
  SetTimer(self:_timerId("GuestQuiet"), GUEST_ANSWER_QUIET_MS, function()
    if generation == self._generation and self._guest == guest and guest.phase == "open" then
      guest.quiet = true
      self:_guestCheckLeave()
    end
  end)
  -- Last: the receiver may send more.
  self:_guestDeliver(text)
end

--- @private
--- @param bytes string What the port sent.
function Session:_guestDeliver(bytes)
  local guest = self._guest
  if not guest then
    return
  end
  if guest.phase == "line" then
    log:debug("Passed over what %s %s said to a line end", guest.kind, Protocol.formatId(guest.id))
    return
  end
  local deliver = guest.deliver
  local ok, err = pcall(deliver, bytes)
  if not ok then
    log:error("Session(%s) serial receive handler failed: %s", self._name, err)
    --#ifdef DRIVERCENTRAL
    diagnostics:captureError(tostring(err), nil, "ToviSession.Deliver")
    --#endif
  end
end

--- Ends the stay early for other work, once the device has answered and gone
--- quiet, or while urgent work waits, once a device that has not answered has
--- had GUEST_SILENT_MS.
--- @private
function Session:_guestCheckLeave()
  local guest = self._guest
  if not guest or guest.phase ~= "open" or #self._queue == 0 then
    return
  end
  if guest.answered then
    if guest.quiet then
      self:_guestLeave()
    end
  elseif guest.listened and self:_urgentWaits() then
    self:_guestLeave()
  end
end

--- Whether an urgent command is queued.
--- @private
--- @return boolean waits True if one is.
function Session:_urgentWaits()
  for _, queued in ipairs(self._queue) do
    if queued.priority == Priority.URGENT then
      return true
    end
  end
  return false
end

--- Writes EXITGUEST, alone, and waits for its verdict.
--- @private
function Session:_guestLeave()
  local guest = self._guest
  guest.phase = "leave"
  guest.leaving = ""
  CancelTimer(self:_timerId("GuestWait"))
  CancelTimer(self:_timerId("GuestQuiet"))
  CancelTimer(self:_timerId("GuestSilent"))
  local generation = self._generation
  SetTimer(self:_timerId("Guest"), EXIT_VERDICT_MS, function()
    if generation == self._generation and self._guest == guest and guest.phase == "leave" then
      log:warn(
        "The controller did not answer EXITGUEST after a serial send to %s %s; checking its command line",
        guest.kind,
        Protocol.formatId(guest.id)
      )
      self:_guestEnded()
    end
  end)
  -- No CR: guest mode answers the token alone, and the CR that brings the prompt
  -- back goes out only behind the verdict.
  log:ultra("Session(%s) guest -> %s", self._name, Protocol.guestExit())
  self:_writeOrLose(Protocol.guestExit())
end

--- Guest mode is over: a bare CR, its prompt and the quiet after it bring the command line back.
--- @private
function Session:_guestEnded()
  -- Another client can end it before anything was written.
  local unwritten = self._inFlight
  self._inFlight = nil
  self:_guestReset()
  -- What waited through the stay goes before the next, or a device driver that
  -- keeps sending holds it off for as long as it sends.
  for _, queued in ipairs(self._queue) do
    if not queued.exchange then
      queued.stayWaited = true
    end
  end
  self._syncAttempts = 0
  self:_startSync()
  if unwritten then
    self:_settle(unwritten, nil, Session.refusal(GUEST_NOT_ENTERED))
  end
end

--- Forgets the stay in guest mode, and its timers.
--- @private
function Session:_guestReset()
  self._guest = nil
  CancelTimer(self:_timerId("Guest"))
  CancelTimer(self:_timerId("GuestWait"))
  CancelTimer(self:_timerId("GuestQuiet"))
  CancelTimer(self:_timerId("GuestSilent"))
end

--------------------------------------------------------------------------------
-- Synchronizing: the greeting, EXITGUEST, the bare CR and the status probe
--------------------------------------------------------------------------------

--- Restarts the wait for the controller's greeting to finish arriving.
--- @private
function Session:_awaitGreeting()
  local generation = self._generation
  local left = GREETING_MAX_MS - (C4:GetTime() - self._openMs)
  SetTimer(self:_timerId("Sync"), math.max(1, math.min(GREETING_QUIET_MS, left)), function()
    if generation == self._generation and self._state == "syncing" and self._syncPhase == "greeting" then
      local head = self._buffer
      self:_startSync()
      self._greetingHead = head
    end
  end)
end

--- Clears what one sync attempt learned.
--- @private
function Session:_resetAttempt()
  self._syncSawPrompt = false
  self._syncHeard = false
  self._syncAnswer = nil
  self._syncExits = false
  self._syncExitAlone = false
  self._syncLatencyMs = 0
  self._greetingHead = ""
end

--- @private
function Session:_startSync()
  self._state = "syncing"
  self:_resetAttempt()
  self._syncAttempts = self._syncAttempts + 1
  CancelTimer(self:_timerId("Settle"))
  self:_syncPrompt()
end

--- @private
--- @param data string Bytes to write while synchronizing.
--- @return boolean written False when the write failed and the session is lost.
function Session:_syncWrite(data)
  log:ultra("Session(%s) sync -> %s", self._name, (data:gsub("\r", "<CR>")))
  return self:_writeOrLose(data)
end

--- Records how long the controller took to answer something in this attempt.
--- @private
--- @param sinceMs number When what it answered was written.
function Session:_noteLatency(sinceMs)
  -- The clock is the wall clock, which can step: keep the result inside the
  -- longest wait there is.
  local took = math.max(0, math.min(C4:GetTime() - sinceMs, PROBE_TIMEOUT_MS))
  self._syncLatencyMs = math.max(self._syncLatencyMs, took)
  self._answerMs = took
end

--- Asks the controller to leave guest mode. Only _syncExpired calls this, for a
--- CR that drew no prompt, when _mayExit allows it.
--- @private
function Session:_syncExit()
  self._syncPhase = "exit"
  self._syncExits = true
  self._exitTried = true
  self._exitLineEnded = false
  self._buffer = ""
  self._exitWrittenMs = C4:GetTime()
  -- Ten minutes that were running already were started on another connection,
  -- and nothing this one is sent can show how that one's guess turned out.
  self._exitBarOwn = not self._exitEarlyBarred
  -- From the moment it is written, so that no way out of this wait skips it.
  self:_barEarlyExit()
  self:_exitWritten()
  local generation = self._generation
  SetTimer(self:_timerId("Sync"), EXIT_VERDICT_MS, function()
    if generation == self._generation and self._state == "syncing" and self._syncPhase == "exit" then
      self:_syncExitEnd()
    end
  end)
  -- No CR: guest mode answers the token alone, and a normal prompt hangs up
  -- only once a CR ends the line.
  self:_syncWrite(Protocol.guestExit())
end

--- Starts the time in which a closed connection is blamed on EXITGUEST.
--- @private
function Session:_exitWritten()
  -- A timer, not the clock, says how recent it is: the clock can step.
  self._exitRecent = true
  local generation = self._generation
  SetTimer(self:_timerId("ExitRecent"), EXIT_ANSWER_MS, function()
    if generation == self._generation then
      self._exitRecent = false
    end
  end)
end

--- Ends the line EXITGUEST is on, the token alone having drawn no verdict.
--- @private
function Session:_syncExitEnd()
  self._exitLineEnded = true
  self:_exitWritten()
  local generation = self._generation
  SetTimer(self:_timerId("Sync"), EXIT_ANSWER_MS, function()
    if generation == self._generation and self._state == "syncing" and self._syncPhase == "exit" then
      self:_syncPrompt()
    end
  end)
  self:_syncWrite("\r")
end

--- Takes the verdict on EXITGUEST from the lines that have arrived whole. A
--- command line in guest mode prints no prompt after it, so it cannot be left to
--- the wait for one.
--- @private
--- @return boolean taken True when the verdict was there and a bare CR has gone out behind it.
function Session:_bareVerdict()
  local text = self._buffer:gsub("\r\n", "\n"):gsub("\r", "\n")
  local lastNewline = text:match(".*()\n")
  if not lastNewline or not self:_noteVerdict(splitLines(text:sub(1, lastNewline - 1))) then
    return false
  end
  self:_syncExited()
  return true
end

--- Goes on from the verdict on EXITGUEST with a bare CR.
--- @private
function Session:_syncExited()
  if not self._exitLineEnded then
    -- This CR ends the line EXITGUEST is on, and a normal prompt hangs up on that.
    self._syncExitAlone = true
    self:_exitWritten()
  end
  self:_syncPrompt()
end

--- Records the controller's verdict on EXITGUEST, if some lines open with it.
--- @private
--- @param lines string[] The lines.
--- @return boolean taken True when it was.
function Session:_noteVerdict(lines)
  if not self._syncExits or self._syncAnswer then
    return false
  end
  local answer = Protocol.exitVerdict(lines)
  if not answer then
    return false
  end
  -- The controller executed EXITGUEST, so its command line works.
  self._syncAnswer = answer
  self._syncHeard = true
  self._silentAttempts = 0
  self:_noteLatency(self._exitWrittenMs)
  return true
end

--- Asks for a prompt with a bare CR.
--- @private
function Session:_syncPrompt()
  self._syncPhase = "prompt"
  self._buffer = ""
  self._syncSilent = true
  self._syncStartMs = C4:GetTime()
  self:_syncWait()
  self:_syncWrite("\r")
end

--- Asks for the system status, which a working command line always answers.
--- @private
function Session:_syncProbe()
  self._syncPhase = "probe"
  self._buffer = ""
  self._syncStartMs = C4:GetTime()
  self:_syncWait()
  self:_syncWrite(Protocol.getStatus() .. "\r")
end

--- How long the line must stay quiet after the answer to the sync's last write.
--- @private
--- @return number quietMs The quiet period.
function Session:_settleMs()
  return (self._syncPhase == "probe" and PROBE_SETTLE_MS or SYNC_SETTLE_MS) + self._syncLatencyMs
end

--- (Re)starts the wait for the answer to the sync's last write and the quiet after it.
--- @private
function Session:_syncWait()
  local generation = self._generation
  local base = self._syncPhase == "probe" and PROBE_TIMEOUT_MS or PROMPT_TIMEOUT_MS
  SetTimer(self:_timerId("Sync"), base + self._syncLatencyMs + self:_settleMs(), function()
    if generation == self._generation and self._state == "syncing" then
      self:_syncExpired()
    end
  end)
end

--- Handles prompt-terminated output that follows a sync attempt's writes.
--- @private
--- @param lines string[] The output's lines, without the prompt that ended it.
--- @param prompts integer How many prompts ended it.
function Session:_syncOutput(lines, prompts)
  if self._syncPhase == "exit" then
    -- A prompt alone proves nothing: only the verdict shows the token was
    -- taken, and that is taken as its line arrives.
    return
  end
  self:_noteVerdict(lines)
  local last = nil
  for _, line in ipairs(lines) do
    if not line:match("^%s*$") then
      last = line
    end
  end
  local answered
  if self._syncPhase == "prompt" then
    -- A prompt with nothing in front of it answers the bare CR. Output in front
    -- is a banner or a reply that was still owed, unless a second prompt came
    -- with it, on the same line or the line before.
    answered = last == nil or prompts > 1 or Protocol.isPrompt(last)
  else
    -- Only the status block answers the status request. A bare prompt is the
    -- CR's, late; anything else is a reply that was still owed.
    answered = Protocol.parseStatus(lines) ~= nil
  end
  if not answered then
    self._syncHeard = true
    return
  end
  if not self._syncSawPrompt then
    self._syncSawPrompt = true
    self:_noteLatency(self._syncStartMs)
    -- The line gets 5 s beyond the quiet period to go quiet in.
    local generation = self._generation
    SetTimer(self:_timerId("Sync"), self:_settleMs() + PROMPT_TIMEOUT_MS, function()
      if generation == self._generation and self._state == "syncing" then
        self:_syncExpired()
      end
    end)
  end
  self:_armSettle()
end

--- Notes that a prompt was heard in output that does not end in one but has a line
--- that starts with one, such as a reply with another client's typing after it.
--- @private
function Session:_scanBuffer()
  local text = self._buffer:gsub("\r\n", "\n"):gsub("\r", "\n")
  for line in (text .. "\n"):gmatch("(.-)\n") do
    if line:match("^%s*[%w%-]+>") then
      self._syncHeard = true
      return
    end
  end
end

--- The wait for the CR's prompt, for the status block, or for the quiet after
--- either ran out.
--- @private
function Session:_syncExpired()
  if self._syncSawPrompt then
    -- An answer shows a working command line. The quiet after it only guards
    -- against replies that were still owed.
    log:info(
      "The controller answered, but its command line has not gone quiet. If another Telnet, SSH, or RS-232 "
        .. "client is using the controller, close it: its command line is shared"
    )
    self:_ready()
    return
  end
  self:_scanBuffer()
  if self._syncPhase == "prompt" then
    if self:_mayExit() then
      self:_syncExit()
    else
      log:debug("The controller did not answer a carriage return; asking for its status instead")
      self:_syncProbe()
    end
    return
  end
  if self._syncHeard then
    -- It is printing prompts in answer to something, just not the two answers
    -- that were asked for. Late output can be taken for a reply from here, but
    -- refusing a controller that answers at all is worse.
    log:info(
      "The controller answered neither a carriage return nor %s as expected; continuing on what it did send",
      Protocol.getStatus()
    )
    self:_ready()
    return
  end
  self._silentAttempts = self._silentAttempts + 1
  if self._syncAttempts < MAX_SYNC_ATTEMPTS then
    log:debug("The controller has answered nothing yet; trying again")
    self:_startSync()
    return
  end
  if not self._everReady then
    log:info(
      "The controller has answered nothing in the %.0f s since the connection opened, having sent %s",
      self:_openSeconds(),
      self:_receivedText()
    )
  end
  self:_lost(NOT_ANSWERING)
end

--- Whether a CR that drew no prompt is followed by EXITGUEST instead of the status request.
--- @private
--- @return boolean exit True when it is.
function Session:_mayExit()
  if self._everReady or self._syncHeard or self._exitTried or self._exitRefused then
    return false
  end
  if self._silentAttempts >= SILENT_BEFORE_EXIT then
    -- Nothing in two rounds, and nothing for the CR written 5 s ago.
    return true
  end
  -- A command line that executes echoes a CR even when it prints no prompt for
  -- it; one in guest mode greets a new connection and then sends nothing at all.
  return self._greeted and self._syncSilent and not self._exitEarlyBarred
end

--- @private
function Session:_armSettle()
  local generation = self._generation
  SetTimer(self:_timerId("Settle"), self:_settleMs(), function()
    if generation ~= self._generation or self._state ~= "syncing" then
      return
    end
    self:_ready()
  end)
end

--- @private
function Session:_ready()
  CancelTimer(self:_timerId("Sync"))
  CancelTimer(self:_timerId("Settle"))
  self._state = "ready"
  self._buffer = ""
  self._syncAttempts = 0
  self._silentAttempts = 0
  local first = not self._everReady
  self._everReady = true
  if self._syncAnswer then
    log:info("The controller was not answering until it was sent EXITGUEST, which it answered '%s'", self._syncAnswer)
  elseif self._syncExits then
    log:info("The controller was not answering until it was sent EXITGUEST, which it did not acknowledge")
  elseif self._syncSawPrompt and self._syncPhase == "probe" then
    log:info(
      "The controller did not answer a carriage return in time; its status reply was used instead, "
        .. "which takes at least 10 s longer"
    )
  else
    log:debug("Session(%s) synchronized with the controller", self._name)
  end
  if first and self._onReady then
    local ok, err = pcall(self._onReady)
    if not ok then
      log:error("Session ready handler failed: %s", err)
      --#ifdef DRIVERCENTRAL
      diagnostics:captureError(tostring(err), nil, "ToviSession.OnReady")
      --#endif
    end
  end
  self:_pump()
end

--- @private
--- @param reason string Why the session gave up.
function Session:_lost(reason)
  log:warn("Session(%s) lost: %s", self._name, reason)
  self:close(reason)
  if self._onLost then
    local ok, err = pcall(self._onLost, reason)
    if not ok then
      log:error("Session lost handler failed: %s", err)
      --#ifdef DRIVERCENTRAL
      diagnostics:captureError(tostring(err), nil, "ToviSession.OnLost")
      --#endif
    end
  end
end

return Session
