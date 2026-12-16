-- Driver-local environment seams on top of c4_shim (see CONTRIBUTING "Driver-local
-- test support"): what the ToVi driver calls that the shim does not model.
--
--  * A virtual clock. The shim's timers either need luasocket's wall clock or fire
--    all at once (ShimFireTimers); the driver's room-off delay, offline debounce,
--    IR hold cap, and session timeouts need time that moves on command.
--    Local.advance(ms) fires due timers in order; os.time() follows the clock.
--  * A list of the Lua errors the driver caught and logged, which ends a suite in
--    a failure.
--  * Recording for proxy notifies, serial writes, fired events, and property
--    writes (written through to Properties, as Director would), and the route
--    the proxy was last told of for each output, which outlives resetRecords as
--    the proxy's own does.
--  * The driver config values CheckMinimumVersion and OPC.Driver_Version read, and
--    the AV switch capabilities a driver size declares (Local.avSize).

require("c4_shim")

local Local = {}

--------------------------------------------------------------------------------
-- Virtual clock
--------------------------------------------------------------------------------

local nowMs = 1700000000 * 1000
local timers = {}
local nextTimerId = 0

--- Current virtual time in milliseconds.
function Local.now()
  return nowMs
end

--- The driver's clock is the virtual one, so elapsed times it measures follow
--- Local.advance.
local shimGetTime = C4.GetTime
function C4:GetTime(...)
  shimGetTime(self, ...) -- the controller's receiver and argument checks; its wall-clock answer is not used
  return nowMs
end

function C4:SetTimer(delayMs, callback, repeating)
  nextTimerId = nextTimerId + 1
  local timer = {
    id = nextTimerId,
    due = nowMs + delayMs,
    delay = delayMs,
    callback = callback,
    repeating = repeating or false,
  }
  timers[timer.id] = timer
  local handle = newproxy(true)
  getmetatable(handle).__index = {
    Cancel = function()
      timers[timer.id] = nil
      return nil
    end,
  }
  timer.handle = handle
  return handle
end

--- Moves the clock forward, firing every timer that comes due, in due order.
--- @param ms integer Milliseconds to advance.
function Local.advance(ms)
  ShimPersistLand()
  local target = nowMs + ms
  while true do
    local nextTimer = nil
    for _, timer in pairs(timers) do
      if
        timer.due <= target
        and (nextTimer == nil or timer.due < nextTimer.due or (timer.due == nextTimer.due and timer.id < nextTimer.id))
      then
        nextTimer = timer
      end
    end
    if not nextTimer then
      break
    end
    nowMs = math.max(nowMs, nextTimer.due)
    if nextTimer.repeating then
      nextTimer.due = nowMs + math.max(1, nextTimer.delay)
    else
      timers[nextTimer.id] = nil
    end
    nextTimer.callback(nextTimer.handle, 0)
  end
  nowMs = target
end

--- Drops every pending timer.
function Local.clearTimers()
  timers = {}
end

local realTime = os.time
os.time = function(t)
  if t ~= nil then
    return realTime(t)
  end
  return math.floor(nowMs / 1000)
end

--------------------------------------------------------------------------------
-- Unseen errors
--------------------------------------------------------------------------------

--- Lua errors that the driver's handlers, timers and promises caught. The driver
--- only logs them, so T.finish fails on any.
Local.errors = {}

local function record(_, err)
  Local.errors[#Local.errors + 1] = tostring(err)
end
ON_HANDLER_ERROR = record
ON_TIMER_ERROR = record
ON_UNHANDLED_REJECTION = function(err)
  record(nil, err)
end

local T = require("testlib")
local finish = T.finish
function T.finish(...)
  T.eq("no Lua error went unseen", Local.errors, {})
  return finish(...)
end

--------------------------------------------------------------------------------
-- Recording
--------------------------------------------------------------------------------

Local.proxy = {}
Local.serial = {}
Local.events = {}
Local.attribs = {}
--- output connection -> "VIDEO"/"AUDIO" -> input connection, from INPUT_OUTPUT_CHANGED.
--- @type table<integer, table<string, integer>>
Local.routes = {}

local shimSendToProxy = C4.SendToProxy
function C4:SendToProxy(...)
  shimSendToProxy(self, ...) -- the controller's argument checks, on the arguments as given
  local idBinding, strCommand, tParams, strMessage = ...
  table.insert(Local.proxy, { binding = idBinding, command = strCommand, params = tParams, message = strMessage })
  if strCommand == "INPUT_OUTPUT_CHANGED" and type(tParams) == "table" then
    local output = tonumber(tParams.OUTPUT)
    local legs = Local.routes[output] or {}
    legs[tParams.VIDEO == "True" and "VIDEO" or "AUDIO"] = tonumber(tParams.INPUT)
    Local.routes[output] = legs
  end
end

--- The encoder the proxy was last told feeds a decoder: "3" for encoder 3, "0"
--- for no input, nil when nothing has been reported for that decoder.
--- @param decoder integer The decoder id.
--- @param leg string|nil "VIDEO" (the default) or "AUDIO".
--- @return string|nil encoder The encoder id.
function Local.source(decoder, leg)
  local input = (Local.routes[1999 + decoder] or {})[leg or "VIDEO"]
  if input == nil then
    return nil
  end
  return tostring(input < 0 and 0 or input - 999)
end

function C4:SendToSerial(idBinding, data)
  table.insert(Local.serial, { binding = idBinding, data = data })
end

function C4:FireEvent(name)
  table.insert(Local.events, name)
end

function C4:FireEventByID(idEvent)
  local event = ShimEvents()[idEvent]
  table.insert(Local.events, event and event.name or ("#" .. tostring(idEvent)))
end

function C4:UpdateProperty(name, value)
  Properties[name] = value
end

function C4:SetPropertyAttribs(name, attribute)
  Local.attribs[name] = attribute
end

function C4:GetDevicesByC4iName()
  return {}
end

--- The driver size whose capabilities GetDriverConfigInfo("capabilities") returns.
--- The source driver.xml holds placeholders until the build expands variants.json.
Local.avSize = { encoders = 64, decoders = 64 }

local realConfigInfo = C4.GetDriverConfigInfo
function C4:GetDriverConfigInfo(section)
  if section == "version" then
    return "20261002"
  elseif section == "minimum_os_version" then
    return "3.3.0"
  elseif section == "capabilities" then
    return string.format(
      "<video_consumer_count>%d</video_consumer_count><video_provider_count>%d</video_provider_count>",
      Local.avSize.encoders,
      Local.avSize.decoders
    )
  end
  return realConfigInfo(self, section)
end

--- Forgets everything recorded so far.
function Local.resetRecords()
  Local.proxy, Local.serial, Local.events = {}, {}, {}
end

--- Proxy messages sent with one command name.
--- @param command string The command.
--- @return table[] messages The matching messages.
function Local.proxyMessages(command)
  local found = {}
  for _, message in ipairs(Local.proxy) do
    if message.command == command then
      found[#found + 1] = message
    end
  end
  return found
end

--- Whether an event with this name fired.
--- @param name string The event name.
--- @return boolean fired True if it fired.
function Local.fired(name)
  for _, event in ipairs(Local.events) do
    if event == name then
      return true
    end
  end
  return false
end

return Local
