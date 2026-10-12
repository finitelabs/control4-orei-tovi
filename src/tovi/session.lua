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
--    any other client can leave it that way. (The driver never enters it.)
--
-- So before the first command, and again after any timeout, the session sends a
-- bare CR and waits for the prompt that answers it: a prompt with nothing in
-- front of it, or a second prompt behind other output, which neither a banner
-- nor a late reply looks like. Then it waits for the line to stay quiet for as
-- long as the controller took to answer, and discards everything up to that
-- point. On a new connection it sends no command until what the controller
-- prints on connect has arrived, so the CR is all that is owed an answer.
--
-- Whether an X4UH-CB answers a bare CR that way has not been seen on one, so a
-- CR that goes unanswered is followed by TOV GET STATUS, which one does answer.
-- Its status block shows a command line that executes just as well.
--
-- EXITGUEST, which leaves guest mode, is a last resort. The API reference calls
-- it harmless at a normal prompt, but a real controller hung up on a driver that
-- opened every connection with it. So it is written only straight after a CR
-- and a status request have both gone unanswered, when there is no working
-- session to lose, and it is followed by the same CR and status request before
-- anything else is tried. If a connection closes within seconds of it, it is
-- never written again.
--
-- The transport is injected (write function + feed()), so the same session runs
-- over a Control4 TCP client, the controller's rear RS-232 port, or a test fake.

local deferred = require("deferred")
local log = require("lib.logging")
local Protocol = require("tovi.protocol")

require("lib.utils")
require("drivers-common-public.global.timer")

--- How long the line must stay quiet after the transport connects before the
--- session writes anything, so the controller's greeting is not taken for an answer.
local GREETING_QUIET_MS = 300

--- The longest the session waits for that quiet.
local GREETING_MAX_MS = 2 * ONE_SECOND

--- Waiting for the prompt that answers a bare CR.
local PROMPT_TIMEOUT_MS = 5 * ONE_SECOND

--- Waiting for the status block when the CR went unanswered: as long as the
--- driver gives a status poll.
local PROBE_TIMEOUT_MS = 15 * ONE_SECOND

--- Waiting for the controller's verdict on EXITGUEST before going on without
--- one, and how soon after it a closed connection is blamed on it.
local EXIT_ANSWER_MS = 5 * ONE_SECOND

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

--- Sync attempts before the session reports the controller unresponsive. One is
--- a CR and then a status request, about 25 s when neither is answered. The
--- second starts with EXITGUEST, 5 s more, unless that has been ruled out.
local MAX_SYNC_ATTEMPTS = 2

--- Why the session gave up synchronizing.
local NOT_ANSWERING = "The controller is not answering commands"

--- Default reply timeout for a command.
local DEFAULT_TIMEOUT_MS = 5 * ONE_SECOND

--- Consecutive command timeouts before the session reports the controller unresponsive.
local MAX_CONSECUTIVE_TIMEOUTS = 3

--- Queue bound; a status poll can always be re-issued, so overflow drops the
--- oldest low-priority command first.
local MAX_QUEUE = 256

--- A receive buffer larger than this without a prompt is garbage; drop it.
local MAX_BUFFER = 256 * 1024

--- @enum SessionPriority
local Priority = {
  HIGH = 1,
  NORMAL = 2,
  LOW = 3,
}

--- @class SessionRequest
--- @field command string The command text, without the CR terminator.
--- @field priority SessionPriority The queue priority.
--- @field key string|nil Coalescing key; a newer request with the same key replaces a queued one.
--- @field timeoutMs integer Reply timeout.
--- @field waiters Deferred[] Deferreds settled with the reply.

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
--- @field _state string "closed", "syncing", or "ready".
--- @field _buffer string Raw received text not yet framed.
--- @field _queue SessionRequest[] Pending requests.
--- @field _inFlight SessionRequest|nil The request awaiting its reply.
--- @field _timeouts integer Consecutive command timeouts.
--- @field _syncAttempts integer Sync attempts since the last success.
--- @field _syncPhase string What the sync is waiting on: "greeting" (nothing written yet), "exit" (the
--- verdict on EXITGUEST), "prompt" (the bare CR's prompt), or "probe" (the status block).
--- @field _syncExits boolean Whether the current sync attempt has written EXITGUEST.
--- @field _syncAnswer string|nil The controller's verdict on EXITGUEST in the current sync attempt.
--- @field _syncStartMs number When the write now awaiting an answer went out.
--- @field _syncLatencyMs number The longest the controller took to answer in the current sync attempt.
--- @field _syncSawPrompt boolean Whether the current sync attempt's CR or status request has been answered.
--- @field _syncHeard boolean Whether any other prompt-terminated output has followed the attempt's writes.
--- @field _guestSuspected boolean Whether a CR and a status request both drew nothing, so EXITGUEST is next.
--- @field _exitRefused boolean Whether a connection closed just after EXITGUEST was written. Never cleared.
--- @field _exitWrittenMs number|nil When EXITGUEST was last written on this connection.
--- @field _openMs number When open() was called.
--- @field _received string The start of what the controller sent before the session was first ready.
--- @field _answered boolean Whether a command has been answered since open().
--- @field _warnedUnsolicited boolean Whether unsolicited output has been reported since open().
--- @field _everReady boolean Whether onReady has been called since open().
--- @field _generation integer Bumped on open/close so stale timers can tell they are stale.
local Session = {}
Session.__index = Session

Session.Priority = Priority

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
  instance._syncStartMs = 0
  instance._syncLatencyMs = 0
  instance._syncSawPrompt = false
  instance._syncHeard = false
  instance._guestSuspected = false
  instance._exitRefused = false
  instance._exitWrittenMs = nil
  instance._openMs = 0
  instance._received = ""
  instance._answered = false
  instance._warnedUnsolicited = false
  instance._everReady = false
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

--- Whether the transport is attached (syncing or ready).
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
  self._answered = false
  self._warnedUnsolicited = false
  self._timeouts = 0
  self._syncAttempts = 0
  self._guestSuspected = false
  self._exitWrittenMs = nil
  self._received = ""
  self._openMs = C4:GetTime()
  self._state = "syncing"
  self._buffer = ""
  self:_resetAttempt()
  self._syncPhase = "greeting"
  CancelTimer(self:_timerId("Settle"))
  self:_awaitGreeting()
end

--- Tells the session that its transport went down under it. Call it before close().
function Session:transportLost()
  if self._state == "closed" then
    return
  end
  local now = C4:GetTime()
  local sinceExit = self._exitWrittenMs and (now - self._exitWrittenMs) or -1
  if sinceExit >= 0 and sinceExit <= EXIT_ANSWER_MS and not self._exitRefused then
    self._exitRefused = true
    log:warn(
      "The connection closed %.1f s after the controller was asked to leave guest mode (EXITGUEST); "
        .. "this driver will not ask it again",
      sinceExit / ONE_SECOND
    )
  end
  if not self._everReady then
    local received = self._received:gsub("%c+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    log:info(
      "The connection closed %.1f s after the controller accepted it, the controller having sent %s",
      math.max(0, now - self._openMs) / ONE_SECOND,
      received ~= "" and ("'" .. received .. "'") or "nothing"
    )
  end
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

--- Queues a command.
--- @param command string The command, without the CR terminator.
--- @param opts { priority: SessionPriority|nil, key: string|nil, timeoutMs: integer|nil }|nil Options.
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
    for _, queued in ipairs(self._queue) do
      if queued.key == key then
        -- Newest intent wins; everyone waiting on the old one gets the new reply.
        log:trace("Session(%s): coalescing '%s' into queued '%s'", self._name, command, queued.command)
        queued.command = command
        queued.waiters[#queued.waiters + 1] = d
        return d
      end
    end
  end
  if #self._queue >= MAX_QUEUE then
    local dropIndex = nil
    for i, queued in ipairs(self._queue) do
      if queued.priority == Priority.LOW then
        dropIndex = i
        break
      end
    end
    if not dropIndex then
      log:warn("Controller command queue is full; dropping '%s'", command)
      return d:reject("Command queue is full")
    end
    local dropped = table.remove(self._queue, dropIndex)
    log:warn("Controller command queue is full; dropping '%s'", dropped.command)
    self:_settle(dropped, nil, "Command queue is full")
  end
  self._queue[#self._queue + 1] = {
    command = command,
    priority = opts.priority or Priority.NORMAL,
    key = key,
    timeoutMs = opts.timeoutMs or DEFAULT_TIMEOUT_MS,
    waiters = { d },
  }
  self:_pump()
  return d
end

--- Feeds received text (already stripped of transport framing such as Telnet).
--- @param text string The received text.
function Session:feed(text)
  if self._state == "closed" or text == nil or text == "" then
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
    if self._syncPhase == "greeting" then
      -- The greeting is still arriving.
      self:_awaitGreeting()
    elseif self._syncSawPrompt then
      -- More data after the prompt: the line is not quiet yet.
      self:_armSettle()
    end
  end
  self:_checkComplete()
end

--- @private
function Session:_checkComplete()
  local text = self._buffer:gsub("\r\n", "\n"):gsub("\r", "\n")
  local lastNewline = text:match(".*()\n")
  local tail = lastNewline and text:sub(lastNewline + 1) or text
  if not Protocol.isPrompt(tail) then
    return
  end
  local body = lastNewline and text:sub(1, lastNewline - 1) or ""
  self._buffer = ""
  local lines = {}
  for line in (body .. "\n"):gmatch("(.-)\n") do
    lines[#lines + 1] = line
  end
  if self._state == "syncing" then
    log:ultra("Session(%s) sync <- %s", self._name, lines)
    -- Whatever arrives before the session has written anything is the greeting.
    if self._syncPhase ~= "greeting" then
      local _, prompts = tail:gsub("[%w%-]+>", "")
      self:_syncOutput(lines, prompts)
    end
    return
  end
  local request = self._inFlight
  if not request then
    log:debug("Unsolicited controller output: %s", lines)
    local text = table.concat(lines, " "):gsub("^%s+", ""):gsub("%s+$", "")
    if not self._warnedUnsolicited and text ~= "" then
      self._warnedUnsolicited = true
      log:warn(
        "The controller sent output this driver did not ask for ('%s'). If another Telnet, SSH, or RS-232 "
          .. "client is using the controller, close it: its command line is shared",
        text:sub(1, 80)
      )
    end
    return
  end
  -- Drop an echo of the command if the server echoes input.
  while #lines > 0 and (lines[1]:match("^%s*$") or lines[1]:gsub("^%s+", ""):gsub("%s+$", "") == request.command) do
    table.remove(lines, 1)
  end
  log:ultra("Session(%s) <- %s", self._name, lines)
  if Protocol.isResetQuestion(lines) then
    -- Any answer but "Yes" cancels; the cancel reply then completes this request.
    log:warn("Controller asked to confirm a reset after '%s'; declining", request.command)
    self:_send("No")
    return
  end
  CancelTimer(self:_timerId("Timeout"))
  self._inFlight = nil
  self._timeouts = 0
  if not self._answered then
    self._answered = true
    if self._onAnswered then
      local ok, handlerErr = pcall(self._onAnswered)
      if not ok then
        log:error("Session answered handler failed: %s", handlerErr)
      end
    end
  end
  local err = Protocol.responseError(lines)
  if err then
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
  local ok, err = pcall(self._write, data .. "\r")
  if not ok then
    log:error("Failed to write to the controller: %s", err)
    self:_lost("Write failed")
  end
end

--- @private
function Session:_pump()
  if self._state ~= "ready" or self._inFlight or #self._queue == 0 then
    return
  end
  local nextIndex = 1
  for i, queued in ipairs(self._queue) do
    if queued.priority < self._queue[nextIndex].priority then
      nextIndex = i
    end
  end
  local request = table.remove(self._queue, nextIndex)
  self._inFlight = request
  self._buffer = ""
  local generation = self._generation
  SetTimer(self:_timerId("Timeout"), request.timeoutMs, function()
    if generation ~= self._generation or self._inFlight ~= request then
      return
    end
    self:_onTimeout(request)
  end)
  self:_send(request.command)
end

--- @private
--- @param request SessionRequest The request that timed out.
function Session:_onTimeout(request)
  self._inFlight = nil
  -- Not ready any more: a waiter that queues its next command from its failure
  -- handler must not get it sent ahead of the resync.
  self._state = "syncing"
  self._timeouts = self._timeouts + 1
  log:warn("Controller did not answer '%s' (%d in a row)", request.command, self._timeouts)
  local generation = self._generation
  self:_settle(request, nil, "Timed out waiting for the controller")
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

--- Restarts the wait for the controller's greeting to finish arriving.
--- @private
function Session:_awaitGreeting()
  local generation = self._generation
  local left = GREETING_MAX_MS - (C4:GetTime() - self._openMs)
  SetTimer(self:_timerId("Sync"), math.max(1, math.min(GREETING_QUIET_MS, left)), function()
    if generation == self._generation and self._state == "syncing" and self._syncPhase == "greeting" then
      self:_startSync()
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
  self._syncLatencyMs = 0
end

--- @private
function Session:_startSync()
  self._state = "syncing"
  self:_resetAttempt()
  self._syncAttempts = self._syncAttempts + 1
  CancelTimer(self:_timerId("Settle"))
  if self._guestSuspected and not self._exitRefused then
    self:_syncExit()
  else
    self:_syncPrompt()
  end
end

--- @private
--- @param data string Bytes to write while synchronizing.
--- @return boolean written False when the write failed and the session is lost.
function Session:_syncWrite(data)
  log:ultra("Session(%s) sync -> %s", self._name, (data:gsub("\r", "<CR>")))
  local ok, err = pcall(self._write, data)
  if not ok then
    log:error("Failed to write to the controller: %s", err)
    self:_lost("Write failed")
  end
  return ok
end

--- Records how long the controller took to answer something in this attempt.
--- @private
--- @param sinceMs number When what it answered was written.
function Session:_noteLatency(sinceMs)
  -- The clock is the wall clock, which can step: keep the result inside the
  -- longest wait there is.
  local took = math.max(0, math.min(C4:GetTime() - sinceMs, PROBE_TIMEOUT_MS))
  self._syncLatencyMs = math.max(self._syncLatencyMs, took)
end

--- Asks the controller to leave guest mode. Only _startSync calls this, after a
--- bare CR and a status request have both gone unanswered.
--- @private
function Session:_syncExit()
  self._syncPhase = "exit"
  self._syncExits = true
  self._buffer = ""
  self._exitWrittenMs = C4:GetTime()
  local generation = self._generation
  SetTimer(self:_timerId("Sync"), EXIT_ANSWER_MS, function()
    if generation == self._generation and self._state == "syncing" and self._syncPhase == "exit" then
      self:_syncPrompt()
    end
  end)
  self:_syncWrite(Protocol.guestExit() .. "\r")
end

--- Asks for a prompt with a bare CR.
--- @private
function Session:_syncPrompt()
  self._syncPhase = "prompt"
  self._buffer = ""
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
  if self._syncExits and not self._syncAnswer then
    local answer = Protocol.responseVerdict(lines)
    if answer then
      -- The controller executed EXITGUEST, so its command line works.
      self._syncAnswer = answer
      self._syncHeard = true
      self._guestSuspected = false
      self:_noteLatency(self._exitWrittenMs)
      if self._syncPhase == "exit" then
        self:_syncPrompt()
      end
      return
    end
  end
  if self._syncPhase == "exit" then
    -- A prompt alone proves nothing: only the verdict shows the token was taken.
    return
  end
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
    -- The wait now knows how slow the controller is.
    self:_syncWait()
  end
  self:_armSettle()
end

--- The wait for the CR's prompt or for the status block ran out.
--- @private
function Session:_syncExpired()
  if not self._syncSawPrompt then
    if self._syncPhase == "prompt" then
      log:debug("The controller did not answer a carriage return; asking for its status instead")
      self:_syncProbe()
      return
    end
    if self._syncHeard then
      -- It is printing prompts in answer to something, just not the two answers
      -- that were asked for. Late output can be taken for a reply from here, but
      -- refusing a controller that an earlier build would have accepted is worse.
      log:info(
        "The controller answered neither a carriage return nor %s as expected; continuing on what it did send",
        Protocol.getStatus()
      )
      self:_ready()
      return
    end
    self._guestSuspected = true
  end
  if self._syncAttempts >= MAX_SYNC_ATTEMPTS then
    self:_lost(NOT_ANSWERING)
  else
    log:debug("The controller is not answering yet; retrying")
    self:_startSync()
  end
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
  self._guestSuspected = false
  local first = not self._everReady
  self._everReady = true
  if self._syncAnswer then
    log:info("The controller was not answering until it was sent EXITGUEST, which it answered '%s'", self._syncAnswer)
  elseif self._syncExits then
    log:info("The controller was not answering until it was sent EXITGUEST, which it did not acknowledge")
  elseif self._syncSawPrompt and self._syncPhase == "probe" then
    log:info("The controller does not answer a carriage return, only commands; connecting takes 10 s longer")
  else
    log:debug("Session(%s) synchronized with the controller", self._name)
  end
  if first and self._onReady then
    local ok, err = pcall(self._onReady)
    if not ok then
      log:error("Session ready handler failed: %s", err)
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
    end
  end
end

return Session
