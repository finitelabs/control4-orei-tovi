-- One start-up step that raises stops nothing else. An endpoint whose bindings cannot be attached at init leaves
-- the endpoints after it with their IR and RS-232 handlers, and a late-init step that raises still lets polling and
-- the connection start. Each error is logged and, in the DriverCentral build, reported once late init has turned
-- Cloud Monitoring on, as are errors in the controller's ready and state handlers and in registering an endpoint
-- found while connected.
--
-- What is reported is what Cloud Monitoring stores: the error as its message, and the traceback without its header.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_start_errors.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local

local POLL_MS = 10 * 1000

local emu = Fixtures.emulator({
  encoders = { [1] = {} },
  decoders = { [1] = { source = 1 }, [2] = { source = 1 }, [3] = { source = 1 }, [4] = { source = 1 } },
})
local decoder4 = emu.decoders[4]
emu:remove("DEC", 4)
local h = Fixtures.boot({ emu = emu })
Local.advance(5000)

--- Errors reported to Cloud Monitoring, in order.
local reported = {}
--- Display names of the dynamic bindings whose attach raises.
local brokenBindings = {}
--- "module.method" -> a test of its arguments; the first call that passes it raises, once.
local raiseWhen = {}

--- Points the modules the driver is about to load at the test's switches.
local function instrument()
  -- Cloud Monitoring on, and what it would store kept here: the build has no server to send it to.
  local diagnostics = require("lib.diagnostics")
  diagnostics._enabled = true
  function diagnostics:setEnabled() end
  function diagnostics:_writeErrorLog(message, traceback, source)
    reported[#reported + 1] = { source = source, message = message, traceback = traceback }
  end
  local bindings = require("lib.bindings")
  local getOrAdd = getmetatable(bindings).getOrAddDynamicBinding
  function bindings:getOrAddDynamicBinding(namespace, key, bindingType, provider, displayName, class)
    if brokenBindings[displayName] then
      error("a broken binding record for " .. displayName)
    end
    return getOrAdd(self, namespace, key, bindingType, provider, displayName, class)
  end
  local function trap(name, object, method)
    local original = object[method]
    object[method] = function(...)
      local test = raiseWhen[name]
      if test and test(...) then
        raiseWhen[name] = nil
        error(name .. " raised")
      end
      return original(...)
    end
  end
  trap("conditionals.upsertConditional", require("lib.conditionals"), "upsertConditional")
  trap("values.update", require("lib.values"), "update")
  trap("persist.get", require("lib.persist"), "get")
  trap("System.restartDebounce", require("tovi.system"), "restartDebounce")
end

--- Reloads the driver over the same storage, as an update does. `beforeLateInit` runs between init and late init.
--- @param beforeLateInit function|nil
local function reload(beforeLateInit)
  OnDriverDestroyed()
  Local.clearTimers()
  T.unload("^lib%.", "^tovi%.", "^constants$")
  ShimUpdateDriver()
  h.net.restore()
  reported = {}
  instrument()
  Fixtures.loadProperties({ ["IP Address"] = "192.168.6.100" })
  h.net = Fixtures.network(emu)
  dofile(Fixtures.DRIVER)
  OnDriverInit()
  if beforeLateInit then
    beforeLateInit()
  end
  -- Called directly: ShimLateInit fails a test on any error late init reports, and these are the point.
  OnDriverLateInit()
end

--- The sources reported, in order.
local function sources()
  local list = {}
  for _, entry in ipairs(reported) do
    list[#list + 1] = entry.source
  end
  return list
end

--- Every dynamic binding's handler, by binding id.
local function handlers()
  local map = {}
  for id in pairs(ShimDynamicBindings()) do
    map[id] = RFP[id]
  end
  return map
end

--- Whether a dynamic binding has a handler the current load attached.
local function attached(name, before)
  local id = Fixtures.bindingId(name)
  return id ~= nil and RFP[id] ~= nil and RFP[id] ~= before[id]
end

--- How many status polls the controller has heard.
local function polls()
  local count = 0
  for _, line in ipairs(emu.log) do
    if line == "TOV GET STATUS" then
      count = count + 1
    end
  end
  return count
end

T.section("One endpoint whose bindings fail at init leaves the endpoints after it attached")
do
  brokenBindings["Decoder 2 IR"] = true
  local before = handlers()
  reload()
  T.eq("Decoder 1's IR is attached", attached("Decoder 1 IR", before), true)
  T.eq("Decoder 2's IR is not", attached("Decoder 2 IR", before), false)
  T.eq("Decoder 3's IR is attached", attached("Decoder 3 IR", before), true)
  T.eq("Decoder 3's RS-232 is attached", attached("Decoder 3 RS-232", before), true)
  T.eq("the error is reported at late init", sources(), { "OnDriverInit.attachEndpointBindings" })
  T.contains("with what raised", reported[1] and reported[1].message or "", "a broken binding record for Decoder 2 IR")
  local traceback = reported[1] and reported[1].traceback or ""
  T.check(
    "and its traceback as Cloud Monitoring's own reports carry one, with no header",
    traceback ~= "" and not traceback:find("stack traceback", 1, true),
    traceback:sub(1, 60)
  )
  Local.advance(5000)
  T.eq("and the driver connects", Properties["Driver Status"], "Connected")
  brokenBindings = {}
end

T.section("A late-init step that raises still lets the connection and polling start")
do
  reload(function()
    raiseWhen["conditionals.upsertConditional"] = function()
      return true
    end
  end)
  T.eq("the conditionals step is reported", sources(), { "OnDriverLateInit.refreshConditionals" })
  Local.advance(5000)
  T.eq("the driver connects", Properties["Driver Status"], "Connected")
  local before = polls()
  Local.advance(2 * POLL_MS)
  T.eq("and polls", polls() > before, true)
end

T.section("Each late-init step runs on its own")
do
  reload(function()
    raiseWhen["values.update"] = function(_, name)
      return name == "Offline Endpoints"
    end
    raiseWhen["persist.get"] = function(_, key)
      return key == "Announced"
    end
  end)
  T.eq(
    "the values and the queued events each fail alone",
    sources(),
    { "OnDriverLateInit.values", "OnDriverLateInit.restoreAnnouncements" }
  )
  Local.advance(5000)
  T.eq("and the driver connects", Properties["Driver Status"], "Connected")
end

T.section("Errors after late init are reported as they happen")
do
  reported = {}
  raiseWhen["System.restartDebounce"] = function()
    return true
  end
  ExecuteCommand("Reconnect", {})
  Local.advance(5000)
  T.eq("the ready handler's error is reported", sources(), { "onControllerReady" })
  T.eq("and the driver still shows Connected", Properties["Driver Status"], "Connected")

  reported = {}
  raiseWhen["values.update"] = function(_, name)
    return name == "Controller Online"
  end
  ExecuteCommand("Reconnect", {})
  Local.advance(5000)
  T.eq("the state handler's error is reported", sources()[1], "onControllerState")

  reported = {}
  brokenBindings["Decoder 4 IR"] = true
  emu.decoders[4] = decoder4
  Local.advance(2 * POLL_MS)
  T.eq("an endpoint that cannot be registered is reported", sources(), { "registerEndpoint" })
  T.contains("naming the binding", reported[1] and reported[1].message or "", "Decoder 4 IR")
  local traceback = reported[1] and reported[1].traceback or ""
  T.check(
    "with its traceback stored as at init, with no header",
    traceback ~= "" and not traceback:find("stack traceback", 1, true),
    traceback:sub(1, 60)
  )
  brokenBindings = {}
end

T.finish()
