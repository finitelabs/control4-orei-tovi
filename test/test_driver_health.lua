-- Pins endpoint health monitoring, which programming relies on to power-cycle a
-- PoE switch port when a decoder drops off the network:
--   * one bad poll never reports an endpoint offline (two in a row do);
--   * Endpoint Offline / Endpoint Online / Endpoint Offline Alert fire on
--     transitions only, each naming its endpoint, and the alert fires once per
--     outage unless a repeat interval is set;
--   * an outage is timed from the first missed poll;
--   * an endpoint the driver itself rebooted does not raise alarms, unless it is
--     still offline when the grace period ends: then it is announced, and its
--     alert has not been used up;
--   * a driver reload neither re-announces nor forgets an outage, re-reads signal
--     and display without firing their events, fetches every endpoint's detail
--     again at once, and destroying the driver does not announce a controller
--     disconnect;
--   * the online and offline conditionals read live state, and missing endpoints
--     can be cleaned up.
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
-- The conditionals' lists are built once the discovery and its names are in.
Local.advance(3000)

--- How many times an event has fired about one endpoint since the fires were cleared.
local function count(event, endpoint)
  local fired = 0
  for _, fire in ipairs(Fixtures.fires) do
    if fire.event == event and fire.endpoint == endpoint then
      fired = fired + 1
    end
  end
  return fired
end

--- The minutes Print Endpoint Report shows an offline endpoint offline for.
local function offlineMinutes(label)
  return tonumber(tostring(Fixtures.reportLine(label)):match("OFFLINE (%d+) min"))
end

T.section("Discovery announces nothing")
do
  T.eq("every endpoint is listed", Fixtures.listItems("Endpoint is online"), {
    "Encoder 1 - TX1",
    "Encoder 2 - TX2",
    "Decoder 1 - RX1",
    "Decoder 2 - RX2",
    "Decoder 3 - RX3",
  })
  T.eq("and online", Fixtures.test("Endpoint is online", "Decoder 2 - RX2"), true)
  T.eq("no endpoint event fired", Fixtures.firesOf("Endpoint Online"), {})
end

T.section("One bad poll is not an outage")
do
  Fixtures.clearFires()
  emu:setOnline("DEC", 2, false)
  Local.advance(POLL_MS)
  T.eq("still online after one poll", Fixtures.test("Endpoint is online", "Decoder 2 - RX2"), true)
  T.eq("no event", Fixtures.firesOf("Endpoint Offline"), {})
  emu:setOnline("DEC", 2, true)
  Local.advance(POLL_MS)
  T.eq("no recovery event either", Fixtures.firesOf("Endpoint Online"), {})
end

T.section("A real outage")
do
  Fixtures.clearFires()
  emu:setOnline("DEC", 2, false)
  Local.advance(2 * POLL_MS)
  T.eq("offline event, for decoder 2", Fixtures.firesOf("Endpoint Offline"), { "Decoder 2" })
  T.eq("summary", Properties["Endpoints"], "2 encoders, 3 decoders (1 offline)")
  T.eq("driver status", Properties["Driver Status"], "Connected (1 offline)")
  T.eq("conditional is offline", Fixtures.test("Endpoint is offline", "Decoder 2 - RX2"), true)
  T.eq("and not online", Fixtures.test("Endpoint is online", "Decoder 2 - RX2"), false)
  T.eq("offline count", Variables["Offline Endpoints"], "1")
end

T.section("Offline alert after the threshold, once")
do
  Fixtures.clearFires()
  -- The outage began at the first missed poll, one poll before it was reported.
  Local.advance(5 * MINUTE_MS - 2 * POLL_MS)
  T.eq("not yet", count("Endpoint Offline Alert", "Decoder 2"), 0)
  Local.advance(POLL_MS)
  T.eq("alert fired five minutes after the first missed poll", Fixtures.firesOf("Endpoint Offline Alert"), {
    "Decoder 2",
  })
  T.check("offline minutes counted", (offlineMinutes("Decoder 2") or 0) >= 5, offlineMinutes("Decoder 2"))
  Fixtures.clearFires()
  Local.advance(20 * MINUTE_MS)
  T.eq("no repeat by default", Fixtures.firesOf("Endpoint Offline Alert"), {})
end

T.section("Repeat interval")
do
  Properties["Offline Alert Repeat (Minutes)"] = "10"
  Fixtures.clearFires()
  Local.advance(10 * MINUTE_MS + POLL_MS)
  T.check("repeated", count("Endpoint Offline Alert", "Decoder 2") >= 1, count("Endpoint Offline Alert", "Decoder 2"))
  Properties["Offline Alert Repeat (Minutes)"] = "0"
end

T.section("Back online")
do
  Fixtures.clearFires()
  Local.resetRecords()
  emu:setOnline("DEC", 2, true)
  Local.advance(POLL_MS)
  T.eq("online", Fixtures.test("Endpoint is online", "Decoder 2 - RX2"), true)
  T.eq("its outage is over in the report", offlineMinutes("Decoder 2"), nil)
  T.eq("online event, then all endpoints online", Local.events, { "Endpoint Online", "All Endpoints Online" })
  T.eq("for decoder 2", Fixtures.firesOf("Endpoint Online"), { "Decoder 2" })
  T.eq("summary", Properties["Endpoints"], "2 encoders, 3 decoders")
end

T.section("Signal and display transitions")
do
  Fixtures.clearFires()
  emu.encoders[1].signal = false
  emu.decoders[1].hdmi = false
  Local.advance(POLL_MS)
  T.eq("signal lost", Fixtures.firesOf("Encoder Signal Changed"), { "Encoder 1 Absent" })
  T.eq("display disconnected", Fixtures.firesOf("Decoder Display Changed"), { "Decoder 1 Disconnected" })
  T.contains("the report agrees on the signal", Fixtures.reportLine("Encoder 1"), "signal no")
  T.contains("and the display", Fixtures.reportLine("Decoder 1"), "display no")
  emu.encoders[1].signal = true
  emu.decoders[1].hdmi = true
  Local.advance(POLL_MS)
  T.eq("signal detected", Fixtures.firesOf("Encoder Signal Changed"), { "Encoder 1 Absent", "Encoder 1 Present" })
  T.eq(
    "display connected",
    Fixtures.firesOf("Decoder Display Changed"),
    { "Decoder 1 Disconnected", "Decoder 1 Connected" }
  )
end

T.section("An endpoint the driver rebooted raises no alarms")
do
  Fixtures.clearFires()
  ExecuteCommand("Reboot Endpoint", { Endpoint = "Decoder 3 - RX3" })
  Local.advance(500)
  emu:setOnline("DEC", 3, false)
  Local.advance(2 * POLL_MS)
  T.eq("its state still tracks reality", Fixtures.test("Endpoint is offline", "Decoder 3 - RX3"), true)
  T.eq("no offline event", count("Endpoint Offline", "Decoder 3"), 0)
  emu:setOnline("DEC", 3, true)
  Local.advance(POLL_MS)
  T.eq("no online event", count("Endpoint Online", "Decoder 3"), 0)
  T.eq("back online", Fixtures.test("Endpoint is online", "Decoder 3 - RX3"), true)
  Local.advance(4 * MINUTE_MS)
  T.eq("nor an offline event once the grace ends", Fixtures.firesOf("Endpoint Offline"), {})
  T.eq("nor an alert", Fixtures.firesOf("Endpoint Offline Alert"), {})
end

T.section("An endpoint that does not come back from its reboot")
do
  -- An alert time shorter than the three-minute grace, and no repeat.
  Properties["Offline Alert (Minutes)"] = "1"
  Local.advance(4 * MINUTE_MS)
  Fixtures.clearFires()
  ExecuteCommand("Reboot Endpoint", { Endpoint = "Decoder 3 - RX3" })
  Local.advance(500)
  emu:setOnline("DEC", 3, false)
  Local.advance(2 * MINUTE_MS)
  T.eq(
    "nothing while the grace lasts",
    { #Fixtures.firesOf("Endpoint Offline"), #Fixtures.firesOf("Endpoint Offline Alert") },
    {
      0,
      0,
    }
  )
  Local.advance(90 * 1000)
  T.eq("announced once it ends", Fixtures.firesOf("Endpoint Offline"), { "Decoder 3" })
  T.eq("with the alert, which the grace did not use up", Fixtures.firesOf("Endpoint Offline Alert"), { "Decoder 3" })
  Local.advance(10 * MINUTE_MS)
  T.eq("once each", { count("Endpoint Offline", "Decoder 3"), count("Endpoint Offline Alert", "Decoder 3") }, { 1, 1 })
  -- Rebooted again, and this time it returns: its outage was announced, so its
  -- return is too, grace or not.
  ExecuteCommand("Reboot Endpoint", { Endpoint = "Decoder 3 - RX3" })
  Local.advance(500)
  emu:setOnline("DEC", 3, true)
  Local.advance(POLL_MS)
  T.eq("and it is announced when it comes back", Fixtures.firesOf("Endpoint Online"), { "Decoder 3" })
  Properties["Offline Alert (Minutes)"] = "5"
end

T.section("A rebooted endpoint that is removed from the system")
do
  Local.advance(4 * MINUTE_MS)
  Fixtures.clearFires()
  ExecuteCommand("Reboot Endpoint", { Endpoint = "Decoder 3 - RX3" })
  Local.advance(500)
  local removed = emu.decoders[3]
  emu:remove("DEC", 3)
  Local.advance(2 * POLL_MS)
  ExecuteCommand("LUA_ACTION", { ACTION = "Remove_Missing_Endpoints", ["Are You Sure?"] = "Yes" })
  Local.advance(4 * MINUTE_MS)
  T.eq("is not announced offline when the grace ends", Fixtures.firesOf("Endpoint Offline"), {})
  -- Paired again: a new endpoint, with nothing held over from the old one.
  emu.decoders[3] = removed
  Local.advance(2 * POLL_MS)
  T.eq("back in the system", Fixtures.test("Endpoint is online", "Decoder 3 - RX3"), true)
  Fixtures.clearFires()
  emu:setOnline("DEC", 3, false)
  Local.advance(2 * POLL_MS)
  T.eq("and its next outage is announced at once", Fixtures.firesOf("Endpoint Offline"), { "Decoder 3" })
  emu:setOnline("DEC", 3, true)
  Local.advance(POLL_MS)
end

T.section("A miss just before the connection drops")
do
  -- Two offline readings make an outage only when they are consecutive polls.
  -- Half an hour apart, across a lost connection, they must not make one that
  -- is already past its alert time.
  Fixtures.clearFires()
  emu:setOnline("DEC", 2, false)
  Local.advance(POLL_MS)
  T.eq("one miss, still online", Fixtures.test("Endpoint is online", "Decoder 2 - RX2"), true)
  h.net.refuse = true
  h.net.current():drop()
  Local.advance(30 * MINUTE_MS)
  h.net.refuse = false
  Local.advance(2 * MINUTE_MS)
  T.eq("reconnected", Variables["Controller Online"], "1")
  T.eq("the outage is reported", Fixtures.firesOf("Endpoint Offline"), { "Decoder 2" })
  T.eq("but not as half an hour old", Fixtures.firesOf("Endpoint Offline Alert"), {})
  T.check("minutes count from the reconnect", (offlineMinutes("Decoder 2") or 99) <= 3, offlineMinutes("Decoder 2"))
  Local.advance(5 * MINUTE_MS)
  T.eq("the alert follows after its own time", Fixtures.firesOf("Endpoint Offline Alert"), { "Decoder 2" })
  emu:setOnline("DEC", 2, true)
  Local.advance(POLL_MS)
end

T.section("A vanished endpoint counts as offline")
do
  Fixtures.clearFires()
  emu:remove("ENC", 2)
  Local.advance(2 * POLL_MS)
  T.eq("offline event", Fixtures.firesOf("Endpoint Offline"), { "Encoder 2" })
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
  Fixtures.clearFires()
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
  T.eq("outage not re-announced", Fixtures.firesOf("Endpoint Offline"), {})
  T.eq("still offline", Fixtures.test("Endpoint is offline", "Encoder 2 - TX2"), true)
  T.eq("healthy endpoints not announced", Fixtures.firesOf("Endpoint Online"), {})
  T.truthy("bindings restored", Fixtures.bindingId("Encoder 2 IR"))
  T.eq("summary", Properties["Endpoints"], "2 encoders, 3 decoders (1 offline)")
  T.eq("the conditionals work again", Fixtures.test("Endpoint is online", "Decoder 1 - RX1"), true)
  T.eq("listing every endpoint at once", #Fixtures.listItems("Endpoint is online"), 5)
  T.contains("signal re-read", Fixtures.reportLine("Encoder 1"), "signal yes")
  T.contains("display re-read", Fixtures.reportLine("Decoder 1"), "display yes")
  T.eq("signal event not fired", Fixtures.firesOf("Encoder Signal Changed"), {})
  T.eq("display event not fired", Fixtures.firesOf("Decoder Display Changed"), {})
end

T.section("Remove Missing Endpoints")
do
  ExecuteCommand("LUA_ACTION", { ACTION = "Remove_Missing_Endpoints", ["Are You Sure?"] = "No" })
  T.truthy("needs confirmation", Fixtures.bindingId("Encoder 2 IR"))
  T.eq("and keeps it listed", Fixtures.listItems("Endpoint is offline")[2], "Encoder 2 - TX2")
  ExecuteCommand("LUA_ACTION", { ACTION = "Remove_Missing_Endpoints", ["Are You Sure?"] = "Yes" })
  T.falsy("ir binding removed", Fixtures.bindingId("Encoder 2 IR"))
  T.falsy("serial binding removed", Fixtures.bindingId("Encoder 2 RS-232"))
  T.excludes("no longer listed", table.concat(Fixtures.listItems("Endpoint is offline"), ","), "Encoder 2")
  T.eq("nor offline", Fixtures.test("Endpoint is offline", "Encoder 2 - TX2"), false)
  T.eq("nor online", Fixtures.test("Endpoint is online", "Encoder 2 - TX2"), false)
  T.eq("summary", Properties["Endpoints"], "1 encoder, 3 decoders")
  T.eq("offline count", Variables["Offline Endpoints"], "0")
  T.truthy("present endpoints kept", Fixtures.bindingId("Encoder 1 IR"))
end

T.section("A refused Decoder Mode or Reboot Endpoint is not an unhandled rejection")
do
  local unhandled = {}
  local hook = ON_UNHANDLED_REJECTION
  ON_UNHANDLED_REJECTION = function(err)
    unhandled[#unhandled + 1] = tostring(err)
  end
  -- Gone from the controller before the driver's next poll, so it refuses both.
  local removed = emu.decoders[3]
  emu:remove("DEC", 3)
  ExecuteCommand("Decoder Mode", { Decoder = "Decoder 3 - RX3", Mode = "Video Wall" })
  ExecuteCommand("Reboot Endpoint", { Endpoint = "Decoder 3 - RX3" })
  Local.advance(2000)
  ON_UNHANDLED_REJECTION = hook
  T.contains("both were sent", table.concat(emu.log, "\n"), "TOV SET DEC 003 REBOOT")
  T.eq("neither reaches the rejection hook", unhandled, {})
  emu.decoders[3] = removed
  Local.advance(2 * POLL_MS)
end

T.section("An outage that spans a reload still ends with All Endpoints Online")
do
  emu:setOnline("DEC", 2, false)
  Local.advance(2 * POLL_MS)
  T.eq("offline before the reload", Fixtures.test("Endpoint is offline", "Decoder 2 - RX2"), true)
  OnDriverDestroyed()
  Local.clearTimers()
  T.unload("^lib%.", "^tovi%.", "^constants$")
  ShimUpdateDriver()
  h.net.restore()
  emu:setOnline("DEC", 2, true)
  Local.resetRecords()
  Fixtures.clearFires()
  h = Fixtures.boot({ emu = emu })
  Local.advance(POLL_MS)
  T.eq("back online", Fixtures.test("Endpoint is online", "Decoder 2 - RX2"), true)
  T.eq("announced, then all endpoints online", Fixtures.firesOf("Endpoint Online"), { "Decoder 2" })
  T.truthy("all endpoints online", Local.fired("All Endpoints Online"))
end

T.finish()
