-- Pins how the system model turns offline readings into outages: two polls in a
-- row make one, whether the endpoint reads offline or is gone from the table. A
-- reading taken between polls makes none, but an outage is timed from it, and the
-- endpoint is out of reach from it until a reading finds it. When every endpoint
-- drops at once, none is offline until more than 15 s later. What an endpoint reads
-- of its signal and its display while it is offline is no change.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_system_debounce.lua)

local T = require("testlib")
local System = require("tovi.system")
local Protocol = require("tovi.protocol")

local ENC = Protocol.Kind.ENCODER
local now = 1000000

--- A system that has seen Encoder 1 and Encoder 2 online.
local function newSystem()
  local system = System:new()
  system:reset()
  system:applyStatus({ encoders = { [1] = { online = true }, [2] = { online = true } }, decoders = {} }, now)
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

for label, rows in pairs({
  ["reads offline"] = { [1] = { online = false }, [2] = { online = true } },
  ["is not in the table"] = { [2] = { online = true } },
}) do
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
    system:applyStatus(
      { encoders = { [1] = { online = true }, [2] = { online = true } }, decoders = {} },
      now + 11,
      true
    )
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
  T.eq("never seen", system:isReachable(ENC, 3), false)
end

T.section("Every endpoint at once")
do
  local function reading(one, two)
    return { encoders = { [1] = { online = one }, [2] = { online = two } }, decoders = {} }
  end

  local system = newSystem()
  local seen = {}
  for poll = 1, 5 do
    seen[poll] = outages(system:applyStatus(reading(false, false), now + poll * 5))
  end
  T.eq("is not believed for 15 s", seen, { 0, 0, 0, 0, 2 })
  T.eq("and is timed from the first reading", system:get(ENC, 1).offlineSince, now + 5)

  system = newSystem()
  system:applyStatus(reading(false, false), now + 5)
  T.eq("one back before the other", outages(system:applyStatus(reading(true, false), now + 15)), 0)
  T.eq("which is back in time", outages(system:applyStatus(reading(true, true), now + 25)), 0)

  system = newSystem()
  system:applyStatus(reading(false, false), now + 5)
  system:applyStatus(reading(true, false), now + 15)
  T.eq("or is not", outages(system:applyStatus(reading(true, false), now + 25)), 1)

  system:applyStatus(reading(true, true), now + 600)
  system:applyStatus(reading(false, false), now + 610)
  T.eq("later on it starts over", outages(system:applyStatus(reading(false, false), now + 620)), 0)

  system = newSystem()
  system:applyStatus(reading(false, false), now + 5)
  system:applyStatus(reading(true, true), now + 15)
  system:applyStatus(reading(true, false), now - 3600)
  T.eq("nor does it outlast a clock that steps back", outages(system:applyStatus(reading(true, false), now - 3590)), 1)

  system = newSystem()
  local polls = 0
  repeat
    polls = polls + 1
    local gone = outages(system:applyStatus(reading(false, polls % 2 == 0), now + polls * 10))
  until gone > 0 or polls == 10
  T.eq("nor hides one that is gone while the other comes and goes", polls, 3)

  system = newSystem()
  system:applyStatus(reading(false, false), now + 5)
  system:restartDebounce()
  system:applyStatus(reading(false, false), now + 60)
  T.eq("as it does after a gap in the polls", outages(system:applyStatus(reading(false, false), now + 70)), 0)
end

T.section("The signal and the display of an offline endpoint")
do
  local function reading(online, on)
    return {
      encoders = { [1] = { online = online, signal = on }, [2] = { online = true, signal = true } },
      decoders = { [1] = { online = online, hdmi = on } },
    }
  end
  --- The signal and display changes a reading reports.
  local function changed(changes)
    local list = {}
    for _, change in ipairs(changes) do
      if change.type == "signal" or change.type == "display" then
        list[#list + 1] = change.type .. " " .. tostring(change.value)
      end
    end
    return list
  end

  local system = System:new()
  system:reset()
  T.eq("the first reading is no change", changed(system:applyStatus(reading(false, false), now)), {})
  T.eq("nor is the first one online", changed(system:applyStatus(reading(true, true), now + 10)), {})
  T.eq("going offline is none", changed(system:applyStatus(reading(false, false), now + 20)), {})
  T.eq("nor is coming back as it was", changed(system:applyStatus(reading(true, true), now + 30)), {})
  T.eq(
    "losing them online is one",
    changed(system:applyStatus(reading(true, false), now + 40)),
    { "signal false", "display false" }
  )
  system:applyStatus(reading(false, false), now + 50)
  T.eq(
    "and so is coming back with them",
    changed(system:applyStatus(reading(true, true), now + 60)),
    { "signal true", "display true" }
  )
end

T.finish()
