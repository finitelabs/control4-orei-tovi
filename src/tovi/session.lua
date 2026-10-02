-- A command session with the ToVi controller over any byte transport.
--
-- The CLI has no request ids: the API reference says to keep one command in
-- flight, collect every line, and wait for the "X4UH-CB>" prompt before sending
-- the next. So the session owns a priority queue, sends one command at a time,
-- and treats the prompt (which arrives without a newline) as the end of the reply.
--
-- Two things can desynchronize prompt counting, and both are handled here:
--  * The controller may print a banner and prompt when the socket opens. Before
--    the first command the session sends a bare CR and waits for a prompt plus a
--    short quiet period, discarding everything up to that point.
--  * A reply that never completes (timeout) may still arrive late and would then
--    complete the next command. After a timeout the session re-synchronizes the
--    same way before sending anything else.
--
-- The transport is injected (write function + feed()), so the same session runs
-- over a Control4 TCP client, the controller's rear RS-232 port, or a test fake.

local deferred = require("deferred")
local log = require("lib.logging")
local Protocol = require("tovi.protocol")

require("lib.utils")
require("drivers-common-public.global.timer")

--- Waiting for the prompt after sending a bare CR.
local SYNC_TIMEOUT_MS = 5 * ONE_SECOND

--- How long the line must stay quiet after a prompt before the session trusts it.
--- Long enough to swallow a second prompt from a connect banner.
local SYNC_SETTLE_MS = 300

--- Sync attempts before the session reports the controller unresponsive.
local MAX_SYNC_ATTEMPTS = 3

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
--- @field onLost fun(reason: string)|nil Called when the controller stops answering.

--- @class Session
--- @field _name string Session name.
--- @field _write fun(data: string) Transport writer.
--- @field _onReady fun()|nil Ready callback.
--- @field _onLost fun(reason: string)|nil Lost callback.
--- @field _state string "closed", "syncing", or "ready".
--- @field _buffer string Raw received text not yet framed.
--- @field _queue SessionRequest[] Pending requests.
--- @field _inFlight SessionRequest|nil The request awaiting its reply.
--- @field _timeouts integer Consecutive command timeouts.
--- @field _syncAttempts integer Sync attempts since the last success.
--- @field _syncSawPrompt boolean Whether the current sync has seen a prompt.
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
  instance._onLost = opts.onLost
  instance._state = "closed"
  instance._buffer = ""
  instance._queue = {}
  instance._inFlight = nil
  instance._timeouts = 0
  instance._syncAttempts = 0
  instance._syncSawPrompt = false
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

--- Attaches the session to a freshly connected transport and starts synchronizing.
function Session:open()
  log:trace("Session(%s):open()", self._name)
  self._generation = self._generation + 1
  self._everReady = false
  self._timeouts = 0
  self._syncAttempts = 0
  self:_startSync()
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
  self._buffer = self._buffer .. text:gsub("%z", "")
  if #self._buffer > MAX_BUFFER then
    log:warn("Controller sent %d bytes without a prompt; discarding", #self._buffer)
    self._buffer = ""
    return
  end
  if self._state == "syncing" and self._syncSawPrompt then
    -- More data after the prompt: the line is not quiet yet.
    self:_armSettle()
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
    self._syncSawPrompt = true
    self:_armSettle()
    return
  end
  local request = self._inFlight
  if not request then
    log:debug("Unsolicited controller output: %s", lines)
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
  self._timeouts = self._timeouts + 1
  log:warn("Controller did not answer '%s' (%d in a row)", request.command, self._timeouts)
  self:_settle(request, nil, "Timed out waiting for the controller")
  if self._timeouts >= MAX_CONSECUTIVE_TIMEOUTS then
    self:_lost("Controller stopped responding")
    return
  end
  -- A late reply would complete the next command; re-synchronize first.
  self._syncAttempts = 0
  self:_startSync()
end

--- @private
function Session:_startSync()
  self._state = "syncing"
  self._buffer = ""
  self._syncSawPrompt = false
  self._syncAttempts = self._syncAttempts + 1
  local generation = self._generation
  CancelTimer(self:_timerId("Settle"))
  SetTimer(self:_timerId("Sync"), SYNC_TIMEOUT_MS, function()
    if generation ~= self._generation or self._state ~= "syncing" then
      return
    end
    if self._syncAttempts >= MAX_SYNC_ATTEMPTS then
      self:_lost("No prompt from the controller")
    else
      log:debug("No prompt from the controller yet; retrying")
      self:_startSync()
    end
  end)
  self:_send("")
end

--- @private
function Session:_armSettle()
  local generation = self._generation
  SetTimer(self:_timerId("Settle"), SYNC_SETTLE_MS, function()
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
  local first = not self._everReady
  self._everReady = true
  log:debug("Session(%s) synchronized with the controller", self._name)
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
