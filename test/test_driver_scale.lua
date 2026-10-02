-- Pins how the driver behaves on a large system, where registering an endpoint's
-- bindings and programming costs a few hundred ms on a controller (a first
-- discovery of 120 endpoints once held the driver for almost six minutes):
--   * discovery registers endpoints one per tick, so a room selection made
--     meanwhile still goes out at once;
--   * the libraries' whole-table saves are batched, not repeated per record;
--   * a routine poll leaves the variables of healthy endpoints alone.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_scale.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local

local SIZE = 32
local POLL_MS = 10 * 1000

local writes = {}
local realPersistSet = C4.PersistSetValue
C4.PersistSetValue = function(self, key, value, encrypted)
  writes[key] = (writes[key] or 0) + 1
  return realPersistSet(self, key, value, encrypted)
end

local encoders, decoders = {}, {}
for i = 1, SIZE do
  encoders[i] = {}
  decoders[i] = { source = i }
end
local h = Fixtures.boot({ connect = false, emulator = { encoders = encoders, decoders = decoders } })
local emu = h.emu

--- Advances in small steps until the first status reply has been applied.
local function advanceToDiscovery()
  for _ = 1, 200 do
    if Properties["Endpoints"] ~= nil and Properties["Endpoints"]:match("^%d+ encoders") then
      return true
    end
    Local.advance(10)
  end
  return false
end

T.section("Discovery is paced")
do
  T.truthy("first status applied", advanceToDiscovery())
  T.eq("summary counts everything at once", Properties["Endpoints"], "32 encoders, 32 decoders")
  T.falsy("last decoder not registered yet", Fixtures.bindingId("Decoder 32 IR"))
  T.eq("its variables wait too", Variables["Decoder 32 Online"], nil)

  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1004", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  Local.advance(100)
  T.eq("a selection during discovery goes out", emu.decoders[1].routes.video, 5)
  T.falsy("while registration is still running", Fixtures.bindingId("Decoder 32 IR"))
end

T.section("Everything registers, with batched saves")
do
  Local.advance(3000)
  T.truthy("last decoder IR binding", Fixtures.bindingId("Decoder 32 IR"))
  T.truthy("last decoder serial binding", Fixtures.bindingId("Decoder 32 RS-232"))
  T.eq("last decoder online variable", Variables["Decoder 32 Online"], "1")
  local names = {}
  for _, event in pairs(ShimEvents()) do
    names[#names + 1] = event.name
  end
  T.contains("last encoder events", table.concat(names, "|"), "Encoder 32 Offline Alert")
  -- One save per record would be 5 * 64 for events alone.
  T.check("events saved in a batch", (writes["Events"] or 0) >= 1 and writes["Events"] <= 2, writes["Events"])
  T.check(
    "conditionals saved in a batch",
    (writes["Conditionals"] or 0) >= 1 and writes["Conditionals"] <= 2,
    writes["Conditionals"]
  )
  T.check(
    "bindings saved in a batch",
    (writes["ConnectionBindings"] or 0) >= 1 and writes["ConnectionBindings"] <= 2,
    writes["ConnectionBindings"]
  )
end

T.section("A poll leaves healthy endpoints alone")
do
  local values = require("lib.values")
  local realUpdate = values.update
  local minuteUpdates = {}
  values.update = function(self, name, ...)
    if name:match("Offline Minutes$") then
      minuteUpdates[#minuteUpdates + 1] = name
    end
    return realUpdate(self, name, ...)
  end
  Local.advance(POLL_MS)
  T.eq("no offline-minute writes while all are online", #minuteUpdates, 0)
  emu:setOnline("DEC", 7, false)
  Local.advance(2 * POLL_MS)
  minuteUpdates = {}
  Local.advance(POLL_MS)
  T.check("only the offline endpoint is updated", #minuteUpdates >= 1, #minuteUpdates)
  local others = 0
  for _, name in ipairs(minuteUpdates) do
    if name ~= "Decoder 7 Offline Minutes" then
      others = others + 1
    end
  end
  T.eq("no other endpoint touched", others, 0)
  values.update = realUpdate
end

T.finish()
