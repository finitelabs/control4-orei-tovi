-- Pins how the system model turns offline readings into outages: two polls in a
-- row make one, whether the endpoint reads offline or is gone from the table. A
-- reading taken between polls makes none, but an outage is timed from it, and the
-- endpoint is out of reach from it until a reading finds it.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_system_debounce.lua)

local T = require("testlib")
local System = require("tovi.system")
local Protocol = require("tovi.protocol")

local ENC = Protocol.Kind.ENCODER
local now = 1000000

--- A system that has seen Encoder 1 online.
local function newSystem()
  local system = System:new()
  system:reset()
  system:applyStatus({ encoders = { [1] = { online = true } }, decoders = {} }, now)
  return system
end

--- How many outages a reading reports.
local function outages(changes)
  local count = 0
  for _, change in ipairs(changes) do
    if change.type == "offline" then
      count = count + 1
    end
  end
  return count
end

for label, rows in pairs({ ["reads offline"] = { [1] = { online = false } }, ["is not in the table"] = {} }) do
  local status = { encoders = rows, decoders = {} }

  T.section("An endpoint that " .. label)
  do
    local system = newSystem()
    local seen = {}
    for reading = 1, 3 do
      seen[reading] = outages(system:applyStatus(status, now + reading, true))
    end
    T.eq("readings between polls make no outage", seen, { 0, 0, 0 })
    T.eq("nor does the first poll", outages(system:applyStatus(status, now + 10)), 0)
    T.eq("nor another reading after it", outages(system:applyStatus(status, now + 11, true)), 0)
    T.eq("the second poll does", outages(system:applyStatus(status, now + 20)), 1)
    T.eq("timed from the first reading", system:get(ENC, 1).offlineSince, now + 1)
  end

  T.section("An endpoint that " .. label .. " and is back between polls")
  do
    local system = newSystem()
    system:applyStatus(status, now + 10)
    system:applyStatus({ encoders = { [1] = { online = true } }, decoders = {} }, now + 11, true)
    T.eq("needs two more polls", outages(system:applyStatus(status, now + 20)), 0)
    T.eq("to be offline", outages(system:applyStatus(status, now + 30)), 1)
    T.eq("from the first of them", system:get(ENC, 1).offlineSince, now + 20)
  end
end

T.section("An endpoint is reachable only while the last status listed it online")
do
  local system = newSystem()
  T.eq("online", system:isReachable(ENC, 1), true)
  system:applyStatus({ encoders = {}, decoders = {} }, now + 10)
  T.eq(
    "missed once, and still reported online",
    { system:get(ENC, 1).online, system:isReachable(ENC, 1) },
    { true, false }
  )
  system:applyStatus({ encoders = {}, decoders = {} }, now + 20)
  T.eq("reported offline", system:isReachable(ENC, 1), false)
  system:applyStatus({ encoders = { [1] = { online = true } }, decoders = {} }, now + 30)
  T.eq("back", system:isReachable(ENC, 1), true)
  T.eq("never seen", system:isReachable(ENC, 2), false)
end

T.finish()
