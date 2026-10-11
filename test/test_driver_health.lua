-- Pins endpoint health monitoring, which programming relies on to power-cycle a
-- PoE switch port when a decoder drops off the network:
--   * one bad poll never reports an endpoint offline (two in a row do);
--   * Offline / Online / Offline Alert events fire on transitions only, and the
--     alert fires once per outage unless a repeat interval is set;
--   * an outage is timed from the first missed poll;
--   * an endpoint the driver itself rebooted does not raise alarms, unless it is
--     still offline when the grace period ends: then it is announced, and its
--     alert has not been used up;
--   * a driver reload neither re-announces nor forgets an outage, re-reads signal
--     and display into their variables without firing their events, fetches every
--     endpoint's detail again at once, and destroying the driver does not announce
--     a controller disconnect;
--   * conditionals read live state, and missing endpoints can be cleaned up.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_health.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local

local POLL_MS = 10 * 1000
local MINUTE_MS = 60 * 1000

local h = Fixtures.boot({
  emulator = {
    encoders = { [1] = {}, [2] = {} },
    decoders = { [1] = { source = 1 }, [2] = { source = 2 }, [3] = {} },
  },
})
local emu = h.emu

--- The id Composer uses for a dynamic conditional.
local function conditionalName(statement)
  for _, conditional in pairs(GetConditionals()) do
    if conditional.condition_statement == statement then
      return conditional.name
    end
  end
  return nil
end

T.section("Programming surface per endpoint")
do
  local names = {}
  for _, event in pairs(ShimEvents()) do
    names[#names + 1] = event.name
  end
  local joined = table.concat(names, "|")
  T.contains("offline event", joined, "Decoder 2 Offline")
  T.contains("alert event", joined, "Decoder 2 Offline Alert")
  T.contains("display event", joined, "Decoder 2 Display Disconnected")
  T.contains("signal event", joined, "Encoder 1 Signal Lost")
  T.truthy("online conditional", conditionalName("Decoder 2 online"))
  T.truthy("display conditional", conditionalName("Decoder 2 display"))
  T.truthy("signal conditional", conditionalName("Encoder 1 input signal"))
  T.eq("offline minutes starts at 0", Variables["Decoder 2 Offline Minutes"], "0")
  T.falsy("nothing fired at discovery", Local.fired("Decoder 2 Online"))
end

T.section("One bad poll is not an outage")
do
  Local.resetRecords()
  emu:setOnline("DEC", 2, false)
  Local.advance(POLL_MS)
  T.eq("still online after one poll", Variables["Decoder 2 Online"], "1")
  T.falsy("no event", Local.fired("Decoder 2 Offline"))
  emu:setOnline("DEC", 2, true)
  Local.advance(POLL_MS)
  T.falsy("no recovery event either", Local.fired("Decoder 2 Online"))
end

T.section("A real outage")
do
  Local.resetRecords()
  emu:setOnline("DEC", 2, false)
  Local.advance(2 * POLL_MS)
  T.eq("offline variable", Variables["Decoder 2 Online"], "0")
  T.truthy("offline event", Local.fired("Decoder 2 Offline"))
  T.truthy("any endpoint offline", Local.fired("Any Endpoint Offline"))
  T.eq("summary", Properties["Endpoints"], "2 encoders, 3 decoders (1 offline)")
  T.eq("driver status", Properties["Driver Status"], "Connected (1 offline)")
  T.eq(
    "conditional is offline",
    TC[conditionalName("Decoder 2 online")]("x", { VALUE = "Online", LOGIC = "EQUAL" }),
    false
  )
  T.eq(
    "conditional NOT_EQUAL",
    TC[conditionalName("Decoder 2 online")]("x", { VALUE = "Online", LOGIC = "NOT_EQUAL" }),
    true
  )
  T.eq("offline count", Variables["Offline Endpoints"], "1")
end

T.section("Offline alert after the threshold, once")
do
  Local.resetRecords()
  -- The outage began at the first missed poll, one poll before it was reported.
  Local.advance(5 * MINUTE_MS - 2 * POLL_MS)
  T.falsy("not yet", Local.fired("Decoder 2 Offline Alert"))
  Local.advance(POLL_MS)
  T.truthy("alert fired five minutes after the first missed poll", Local.fired("Decoder 2 Offline Alert"))
  T.check(
    "offline minutes counted",
    tonumber(Variables["Decoder 2 Offline Minutes"]) >= 5,
    Variables["Decoder 2 Offline Minutes"]
  )
  Local.resetRecords()
  Local.advance(20 * MINUTE_MS)
  T.falsy("no repeat by default", Local.fired("Decoder 2 Offline Alert"))
end

T.section("Repeat interval")
do
  Properties["Offline Alert Repeat (Minutes)"] = "10"
  Local.resetRecords()
  Local.advance(10 * MINUTE_MS + POLL_MS)
  T.truthy("repeated", Local.fired("Decoder 2 Offline Alert"))
  Properties["Offline Alert Repeat (Minutes)"] = "0"
end

T.section("Back online")
do
  Local.resetRecords()
  emu:setOnline("DEC", 2, true)
  Local.advance(POLL_MS)
  T.eq("online variable", Variables["Decoder 2 Online"], "1")
  T.eq("offline minutes reset", Variables["Decoder 2 Offline Minutes"], "0")
  T.truthy("online event", Local.fired("Decoder 2 Online"))
  T.truthy("all endpoints online", Local.fired("All Endpoints Online"))
  T.eq("summary", Properties["Endpoints"], "2 encoders, 3 decoders")
end

T.section("Signal and display transitions")
do
  Local.resetRecords()
  emu.encoders[1].signal = false
  emu.decoders[1].hdmi = false
  Local.advance(POLL_MS)
  T.truthy("signal lost", Local.fired("Encoder 1 Signal Lost"))
  T.truthy("display disconnected", Local.fired("Decoder 1 Display Disconnected"))
  T.eq("signal variable", Variables["Encoder 1 Signal"], "0")
  T.eq("display variable", Variables["Decoder 1 Display Connected"], "0")
  emu.encoders[1].signal = true
  emu.decoders[1].hdmi = true
  Local.advance(POLL_MS)
  T.truthy("signal detected", Local.fired("Encoder 1 Signal Detected"))
  T.truthy("display connected", Local.fired("Decoder 1 Display Connected"))
end

T.section("An endpoint the driver rebooted raises no alarms")
do
  Local.resetRecords()
  ExecuteCommand("Reboot Endpoint", { Endpoint = "Decoder 3 - RX3" })
  Local.advance(500)
  emu:setOnline("DEC", 3, false)
  Local.advance(2 * POLL_MS)
  T.eq("variable still tracks reality", Variables["Decoder 3 Online"], "0")
  T.falsy("no offline event", Local.fired("Decoder 3 Offline"))
  emu:setOnline("DEC", 3, true)
  Local.advance(POLL_MS)
  T.falsy("no online event", Local.fired("Decoder 3 Online"))
  T.eq("back online", Variables["Decoder 3 Online"], "1")
  Local.advance(4 * MINUTE_MS)
  T.falsy("nor an offline event once the grace ends", Local.fired("Decoder 3 Offline"))
  T.falsy("nor any endpoint offline", Local.fired("Any Endpoint Offline"))
  T.falsy("nor an alert", Local.fired("Decoder 3 Offline Alert"))
end

T.section("An endpoint that does not come back from its reboot")
do
  local function count(name)
    local fired = 0
    for _, event in ipairs(Local.events) do
      if event == name then
        fired = fired + 1
      end
    end
    return fired
  end
  -- An alert time shorter than the three-minute grace, and no repeat.
  Properties["Offline Alert (Minutes)"] = "1"
  Local.advance(4 * MINUTE_MS)
  Local.resetRecords()
  ExecuteCommand("Reboot Endpoint", { Endpoint = "Decoder 3 - RX3" })
  Local.advance(500)
  emu:setOnline("DEC", 3, false)
  Local.advance(2 * MINUTE_MS)
  T.eq("nothing while the grace lasts", { count("Decoder 3 Offline"), count("Decoder 3 Offline Alert") }, { 0, 0 })
  Local.advance(90 * 1000)
  T.eq("announced once it ends", count("Decoder 3 Offline"), 1)
  T.eq("with the alert, which the grace did not use up", count("Decoder 3 Offline Alert"), 1)
  T.truthy("and any endpoint offline", Local.fired("Any Endpoint Offline"))
  Local.advance(10 * MINUTE_MS)
  T.eq("once each", { count("Decoder 3 Offline"), count("Decoder 3 Offline Alert") }, { 1, 1 })
  -- Rebooted again, and this time it returns: its outage was announced, so its
  -- return is too, grace or not.
  ExecuteCommand("Reboot Endpoint", { Endpoint = "Decoder 3 - RX3" })
  Local.advance(500)
  emu:setOnline("DEC", 3, true)
  Local.advance(POLL_MS)
  T.truthy("and it is announced when it comes back", Local.fired("Decoder 3 Online"))
  Properties["Offline Alert (Minutes)"] = "5"
end

T.section("A rebooted endpoint that is removed from the system")
do
  Local.advance(4 * MINUTE_MS)
  Local.resetRecords()
  ExecuteCommand("Reboot Endpoint", { Endpoint = "Decoder 3 - RX3" })
  Local.advance(500)
  local removed = emu.decoders[3]
  emu:remove("DEC", 3)
  Local.advance(2 * POLL_MS)
  ExecuteCommand("LUA_ACTION", { ACTION = "Remove_Missing_Endpoints", ["Are You Sure?"] = "Yes" })
  Local.advance(4 * MINUTE_MS)
  T.falsy("is not announced offline when the grace ends", Local.fired("Any Endpoint Offline"))
  -- Paired again: a new endpoint, with nothing held over from the old one.
  emu.decoders[3] = removed
  Local.advance(2 * POLL_MS)
  T.eq("back in the system", Variables["Decoder 3 Online"], "1")
  Local.resetRecords()
  emu:setOnline("DEC", 3, false)
  Local.advance(2 * POLL_MS)
  T.truthy("and its next outage is announced at once", Local.fired("Decoder 3 Offline"))
  emu:setOnline("DEC", 3, true)
  Local.advance(POLL_MS)
end

T.section("A miss just before the connection drops")
do
  -- Two offline readings make an outage only when they are consecutive polls.
  -- Half an hour apart, across a lost connection, they must not make one that
  -- is already past its alert time.
  Local.resetRecords()
  emu:setOnline("DEC", 2, false)
  Local.advance(POLL_MS)
  T.eq("one miss, still online", Variables["Decoder 2 Online"], "1")
  h.net.refuse = true
  h.net.current():drop()
  Local.advance(30 * MINUTE_MS)
  h.net.refuse = false
  Local.advance(2 * MINUTE_MS)
  T.eq("reconnected", Variables["Controller Online"], "1")
  T.truthy("the outage is reported", Local.fired("Decoder 2 Offline"))
  T.falsy("but not as half an hour old", Local.fired("Decoder 2 Offline Alert"))
  T.check("minutes count from the reconnect", tonumber(Variables["Decoder 2 Offline Minutes"]) <= 3)
  Local.advance(5 * MINUTE_MS)
  T.truthy("the alert follows after its own time", Local.fired("Decoder 2 Offline Alert"))
  emu:setOnline("DEC", 2, true)
  Local.advance(POLL_MS)
end

T.section("A vanished endpoint counts as offline")
do
  Local.resetRecords()
  emu:remove("ENC", 2)
  Local.advance(2 * POLL_MS)
  T.truthy("offline event", Local.fired("Encoder 2 Offline"))
end

T.section("Driver reload keeps the outage")
do
  Local.resetRecords()
  OnDriverDestroyed()
  T.falsy("destroying the driver announces no disconnect", Local.fired("Controller Disconnected"))
  Local.clearTimers()
  -- A reload is a fresh Lua state over the same persistent storage.
  T.unload("^lib%.", "^tovi%.", "^constants$")
  ShimUpdateDriver()
  h.net.restore()
  local logged = #emu.log
  h = Fixtures.boot({ emu = emu })
  emu = h.emu
  -- Restored endpoints are not known to be there until the first status, and
  -- details hold what a status does not, such as whether an output is on.
  local details = {}
  for i = logged + 1, #emu.log do
    details[#details + 1] = emu.log[i]:match("^TOV GET (%u+ %d+) STATUS$")
  end
  table.sort(details)
  T.eq("every endpoint's detail is fetched again at once", details, { "DEC 001", "DEC 002", "DEC 003", "ENC 001" })
  T.falsy("outage not re-announced", Local.fired("Encoder 2 Offline"))
  T.eq("still offline", Variables["Encoder 2 Online"], "0")
  T.falsy("healthy endpoints not announced", Local.fired("Decoder 1 Online"))
  T.truthy("bindings restored", Fixtures.bindingId("Encoder 2 IR"))
  T.eq("summary", Properties["Endpoints"], "2 encoders, 3 decoders (1 offline)")
  T.truthy("conditional still works", TC[conditionalName("Decoder 1 online")]("x", { VALUE = "Online" }))
  T.eq("signal re-read", Variables["Encoder 1 Signal"], "1")
  T.eq("display re-read", Variables["Decoder 1 Display Connected"], "1")
  T.falsy("signal event not fired", Local.fired("Encoder 1 Signal Detected"))
  T.falsy("display event not fired", Local.fired("Decoder 1 Display Connected"))
end

T.section("Remove Missing Endpoints")
do
  ExecuteCommand("LUA_ACTION", { ACTION = "Remove_Missing_Endpoints", ["Are You Sure?"] = "No" })
  T.truthy("needs confirmation", Fixtures.bindingId("Encoder 2 IR"))
  ExecuteCommand("LUA_ACTION", { ACTION = "Remove_Missing_Endpoints", ["Are You Sure?"] = "Yes" })
  T.falsy("ir binding removed", Fixtures.bindingId("Encoder 2 IR"))
  T.falsy("serial binding removed", Fixtures.bindingId("Encoder 2 RS-232"))
  T.eq("variable removed", Variables["Encoder 2 Online"], nil)
  T.falsy("conditional removed", conditionalName("Encoder 2 online"))
  T.eq("summary", Properties["Endpoints"], "1 encoder, 3 decoders")
  T.truthy("present endpoints kept", Fixtures.bindingId("Encoder 1 IR"))
end

T.section("An outage that spans a reload still ends with All Endpoints Online")
do
  emu:setOnline("DEC", 2, false)
  Local.advance(2 * POLL_MS)
  T.eq("offline before the reload", Variables["Decoder 2 Online"], "0")
  OnDriverDestroyed()
  Local.clearTimers()
  T.unload("^lib%.", "^tovi%.", "^constants$")
  ShimUpdateDriver()
  h.net.restore()
  emu:setOnline("DEC", 2, true)
  Local.resetRecords()
  h = Fixtures.boot({ emu = emu })
  Local.advance(POLL_MS)
  T.eq("back online", Variables["Decoder 2 Online"], "1")
  T.truthy("all endpoints online", Local.fired("All Endpoints Online"))
end

T.finish()
