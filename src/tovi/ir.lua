-- An IR emitter behind one IR_OUT provider binding.
--
-- Any Control4 IR device driver (.c4i or DriverWorks) bound to the binding sends
-- its codes here. Director delivers them as ReceivedFromProxy commands:
--   PULSE                     send once (honoring repeat count and delays)
--   START / FORCE_START       button held: keep sending until STOP
--   STOP / FORCE_STOP         button released
-- with tParams.data holding XML: a single <ircode> (pattern, altpattern,
-- repeatcount, delayafter) or a <codes> macro of <ircode> and <delay> nodes. The
-- pattern is Pronto hex, which is exactly the "hex words" the controller's
-- "IR SEND" takes, so codes pass through unconverted, except that a code's repeats
-- are joined into one longer code.
--
-- Jobs run one at a time in arrival order, so a multi-digit channel macro or a
-- fast run of presses comes out in order. A held button re-sends on an interval,
-- capped so a lost STOP can never leave an emitter running.

local log = require("lib.logging")
local Protocol = require("tovi.protocol")

require("lib.utils")
require("drivers-common-public.global.timer")

--- Gap between re-sends while a button is held.
local HOLD_INTERVAL_MS = 150

--- A held button stops repeating after this long even without a STOP.
local HOLD_MAX_MS = 15 * ONE_SECOND

--- A code with a higher repeat count is sent this many times.
local MAX_REPEAT = 10

--- Queued jobs per emitter; presses beyond this are dropped.
local MAX_JOBS = 20

--- @class IrStep
--- @field pattern string|nil Normalized Pronto code (nil for a pure delay step).
--- @field altPattern string|nil Normalized alternate (toggle) code.
--- @field repeatCount integer Times to send the code.
--- @field delayAfterMs integer Pause after the code (or the whole step, for a delay).

--- @class IrJob
--- @field steps IrStep[] What to send.
--- @field hold boolean Whether this is a held button (repeat until STOP).

--- @class IrEmitterOptions
--- @field name string Name used for logs and timer ids.
--- @field send fun(words: string): Deferred Sends one Pronto code out of the endpoint.
--- @field honorRepeat (fun(): boolean)|nil Whether to send a code repeatcount times (default true).

--- @class IrEmitter
--- @field _name string Emitter name.
--- @field _send fun(words: string): Deferred Code sender.
--- @field _honorRepeat fun(): boolean Repeat policy.
--- @field _jobs IrJob[] Pending jobs.
--- @field _running boolean Whether a job is in progress.
--- @field _holding boolean Whether a held button is repeating.
--- @field _holdStartMs number When the current hold began.
--- @field _useAlt boolean Whether the next press uses its alternate pattern.
--- @field _generation integer Bumped by stop() so stale callbacks give up.
local IrEmitter = {}
IrEmitter.__index = IrEmitter

--- Creates a new emitter.
--- @param opts IrEmitterOptions The emitter options.
--- @return IrEmitter emitter A new emitter.
function IrEmitter:new(opts)
  local instance = setmetatable({}, self)
  instance._name = opts.name or "IR"
  instance._send = opts.send
  instance._honorRepeat = opts.honorRepeat or function()
    return true
  end
  instance._jobs = {}
  instance._running = false
  instance._holding = false
  instance._holdStartMs = 0
  instance._useAlt = false
  instance._generation = 0
  return instance
end

--- Parses the XML Director sends with an IR command.
--- @param data string|nil The tParams.data payload.
--- @param name string The emitter's name, for the warning when a code cannot be sent.
--- @return IrStep[] steps The steps, empty when nothing usable was sent.
function IrEmitter.parse(data, name)
  local steps = {}
  if type(data) ~= "string" or data == "" then
    log:warn("%s: the bound device sent no IR code", name)
    return steps
  end
  if not data:find("<", 1, true) then
    -- Not XML: accept a bare Pronto code (as a programming command sends it).
    local words, err = Protocol.normalizePronto(data)
    if words then
      steps[1] = { pattern = words, repeatCount = 1, delayAfterMs = 0 }
    else
      log:warn("%s: cannot send an IR code: %s", name, err)
    end
    return steps
  end
  -- Not lib.utils' ParseXml, which groups nodes by tag: a macro's codes and delays
  -- have to stay in order.
  local ok, root = pcall(C4.ParseXml, C4, data)
  if not ok or type(root) ~= "table" then
    log:warn("%s: unreadable IR payload: %s", name, data)
    return steps
  end
  local function readCode(node)
    local fields = {}
    for _, child in ipairs(node.ChildNodes or {}) do
      fields[string.lower(child.Name or "")] = child.Value
    end
    local words, err = Protocol.normalizePronto(fields.pattern)
    if not words then
      log:warn("%s: cannot send IR code '%s': %s", name, fields.name or fields.id or "?", err)
      return nil
    end
    local alt = nil
    if type(fields.altpattern) == "string" and fields.altpattern:match("%x") then
      alt = Protocol.normalizePronto(fields.altpattern)
    end
    return {
      pattern = words,
      altPattern = alt,
      repeatCount = math.max(1, math.min(tonumber(fields.repeatcount) or 1, MAX_REPEAT)),
      delayAfterMs = math.max(0, tonumber(fields.delayafter) or 0),
    }
  end
  local rootName = string.lower(root.Name or "")
  if rootName == "ircode" then
    steps[#steps + 1] = readCode(root)
  else
    for _, node in ipairs(root.ChildNodes or {}) do
      local name = string.lower(node.Name or "")
      if name == "ircode" then
        steps[#steps + 1] = readCode(node)
      elseif name == "delay" then
        steps[#steps + 1] = { repeatCount = 0, delayAfterMs = math.max(0, tonumber(node.Value) or 0) }
      end
    end
  end
  return steps
end

--- Handles an IR command from the bound device driver.
--- @param command string PULSE, START, FORCE_START, STOP, or FORCE_STOP.
--- @param data string|nil The tParams.data payload.
function IrEmitter:handle(command, data)
  log:trace("IrEmitter(%s):handle(%s)", self._name, command)
  if command == "STOP" or command == "FORCE_STOP" then
    self._holding = false
    -- A release can overtake its own press while that press waits in the queue;
    -- the press then goes out once instead of repeating until the safety cap.
    for _, job in ipairs(self._jobs) do
      job.hold = false
    end
    return
  end
  if command ~= "PULSE" and command ~= "START" and command ~= "FORCE_START" then
    log:debug("Ignoring IR command %s on %s", command, self._name)
    return
  end
  local steps = IrEmitter.parse(data, self._name)
  if #steps == 0 then
    return
  end
  if #self._jobs >= MAX_JOBS then
    log:warn("IR queue for %s is full; dropping a %s", self._name, command)
    return
  end
  -- Only a single code can be held; a held macro is sent once.
  local hold = command ~= "PULSE" and #steps == 1 and steps[1].pattern ~= nil
  self._jobs[#self._jobs + 1] = { steps = steps, hold = hold }
  self:_next()
end

--- Cancels everything queued or repeating (e.g. when the binding goes away).
function IrEmitter:stop()
  self._generation = self._generation + 1
  self._jobs = {}
  self._running = false
  self._holding = false
  CancelTimer(self:_timerId())
end

--- @private
--- @return string id This emitter's timer id.
function IrEmitter:_timerId()
  return "ToviIr:" .. self._name
end

--- @private
--- Picks the code to send for a step. Toggle codes (RC5/RC6) alternate between
--- pattern and altpattern on successive presses: one flag per output flips after
--- every press, whether or not that code has an alternate. A held button is one
--- press, so the flag stays put while it repeats and flips when it is released.
--- @param step IrStep The step.
--- @return string words The code, holding its repeats where it can.
--- @return integer times How many times to send it.
function IrEmitter:_codeFor(step)
  local words = self._useAlt and step.altPattern or step.pattern --[[@as string]]
  local times = self._honorRepeat() and step.repeatCount or 1
  local joined = Protocol.repeatPronto(words, times)
  if joined then
    return joined, 1
  end
  return words, times
end

--- @private
function IrEmitter:_next()
  if self._running or #self._jobs == 0 then
    return
  end
  local job = table.remove(self._jobs, 1)
  self._running = true
  self._holding = job.hold
  self._holdStartMs = C4:GetTime()
  local generation = self._generation
  local stepIndex, sent = 1, 0

  local function finish()
    if generation ~= self._generation then
      return
    end
    if job.hold then
      self._useAlt = not self._useAlt
    end
    self._running = false
    self._holding = false
    self:_next()
  end

  local function advance()
    if generation ~= self._generation then
      return
    end
    local step = job.steps[stepIndex]
    if not step then
      return finish()
    end
    if not step.pattern then
      stepIndex, sent = stepIndex + 1, 0
      delay(step.delayAfterMs):next(advance)
      return
    end
    local words, times = self:_codeFor(step)
    if job.hold and sent >= 1 then
      -- Held: keep re-sending until STOP or the safety cap. The cap runs on the
      -- clock, because sends that time out take far longer than the gaps; a clock
      -- that has been set back ends the hold rather than extending it.
      local heldMs = C4:GetTime() - self._holdStartMs
      if not self._holding or heldMs < 0 or heldMs >= HOLD_MAX_MS then
        if self._holding then
          log:warn("IR hold on %s exceeded %d s without a STOP; stopping", self._name, HOLD_MAX_MS / ONE_SECOND)
        end
        return finish()
      end
      SetTimer(self:_timerId(), HOLD_INTERVAL_MS, function()
        if generation ~= self._generation then
          return
        end
        if not self._holding then
          return finish()
        end
        sent = sent + 1
        self._send(words):next(advance, advance)
      end)
      return
    end
    if not job.hold and sent >= times then
      self._useAlt = not self._useAlt
      stepIndex, sent = stepIndex + 1, 0
      delay(step.delayAfterMs):next(advance)
      return
    end
    sent = sent + 1
    self._send(words):next(advance, function(err)
      log:warn("IR send on %s failed: %s", self._name, err)
      advance()
    end)
  end

  advance()
end

return IrEmitter
