-- Pins the programming surface, one fixed set for any number of endpoints:
--   * an endpoint event fires once per change, and the conditionals name the
--     endpoint it is about until the next endpoint event; events from one poll
--     go out one at a time, in order, at least 250 ms apart, after the poll has
--     updated Offline Endpoints, and All Endpoints Online comes after them;
--   * the signal and display conditionals hold the state their event reported,
--     not the live one, and hold for neither value after any other endpoint
--     event; All Endpoints Online and the controller events leave them as they
--     were;
--   * the online and offline conditionals read live state; the lists follow
--     endpoints as they are discovered, renamed, and removed, a renamed
--     endpoint's old item still matches, and an item that names no known
--     endpoint is false in every conditional;
--   * the controller connection conditional follows the connection;
--   * Endpoint Offline Alert fires at the Offline Alert time, and again at each
--     Offline Alert Repeat, for each endpoint on its own clock.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_programming.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local

local POLL_MS = 10 * 1000
local MINUTE_MS = 60 * 1000
local GAP_MS = 250

local h = Fixtures.boot({
  emulator = {
    encoders = { [1] = {}, [2] = {}, [3] = {} },
    decoders = { [1] = { source = 1 }, [2] = { source = 2 }, [3] = {} },
  },
})
local emu = h.emu
-- The lists are built once the discovery and its names are in.
Local.advance(3000)

--- Every recorded fire as "event: endpoint", in order.
local function fired()
  local list = {}
  for _, fire in ipairs(Fixtures.fires) do
    list[#list + 1] = fire.event .. ": " .. tostring(fire.endpoint)
  end
  return list
end

--- The smallest gap between consecutive recorded fires, in ms.
local function smallestGap()
  local smallest = math.huge
  for i = 2, #Fixtures.fires do
    smallest = math.min(smallest, Fixtures.fires[i].at - Fixtures.fires[i - 1].at)
  end
  return smallest
end

--- Every conditional's answer for one VALUE, both ways.
local function answers(value)
  local list = {}
  for _, statement in ipairs({ "Event endpoint", "Endpoint is online", "Endpoint is offline" }) do
    for _, logic in ipairs({ "EQUAL", "NOT_EQUAL" }) do
      list[#list + 1] = Fixtures.test(statement, value, logic)
    end
  end
  return list
end

local ALL_FALSE = { false, false, false, false, false, false }

T.section("The lists hold every discovered endpoint")
do
  local endpoints = {
    "Encoder 1 - TX1",
    "Encoder 2 - TX2",
    "Encoder 3 - TX3",
    "Decoder 1 - RX1",
    "Decoder 2 - RX2",
    "Decoder 3 - RX3",
  }
  T.eq("event endpoint", Fixtures.listItems("Event endpoint"), endpoints)
  T.eq("endpoint is online", Fixtures.listItems("Endpoint is online"), endpoints)
  T.eq("endpoint is offline", Fixtures.listItems("Endpoint is offline"), endpoints)
  T.eq(
    "is or is not the event endpoint",
    Fixtures.conditional("Event endpoint").description,
    "NAME event endpoint is LOGIC STRING"
  )
  T.eq(
    "online needs no LOGIC",
    Fixtures.conditional("Endpoint is online").description,
    "NAME endpoint STRING is online"
  )
  T.eq("nor offline", Fixtures.conditional("Endpoint is offline").description, "NAME endpoint STRING is offline")
  T.eq("discovery fires only the connection", fired(), { "Controller Connected: nil" })
  T.eq("so there is no event endpoint yet", Fixtures.eventEndpoint(), nil)
  T.eq("and no state reported", {
    Fixtures.test("EVENT_ENDPOINT_SIGNAL", "Present"),
    Fixtures.test("EVENT_ENDPOINT_SIGNAL", "Absent"),
    Fixtures.test("EVENT_ENDPOINT_DISPLAY", "Connected"),
    Fixtures.test("EVENT_ENDPOINT_DISPLAY", "Disconnected"),
  }, { false, false, false, false })
  T.eq("is not Decoder 1 when there is none", Fixtures.test("Event endpoint", "Decoder 1 - RX1", "NOT_EQUAL"), true)
end

T.section("Endpoint Offline names its endpoint, once")
do
  Fixtures.clearFires()
  emu:setOnline("DEC", 2, false)
  Local.advance(POLL_MS)
  T.eq("not after one missed poll", fired(), {})
  Local.advance(POLL_MS)
  T.eq("fired for decoder 2", fired(), { "Endpoint Offline: Decoder 2" })
  T.eq("after Offline Endpoints counts it", Fixtures.fires[1].offline, "1")
  Local.advance(3 * POLL_MS)
  T.eq("and only once", #Fixtures.fires, 1)
  T.eq("it stays the event endpoint", Fixtures.test("Event endpoint", "Decoder 2 - RX2"), true)
  T.eq("which is not another", Fixtures.test("Event endpoint", "Decoder 1 - RX1"), false)
  T.eq("is not: false for it", Fixtures.test("Event endpoint", "Decoder 2 - RX2", "NOT_EQUAL"), false)
  T.eq("is not: true for another", Fixtures.test("Event endpoint", "Encoder 2 - TX2", "NOT_EQUAL"), true)
  T.eq("decoder 2 is offline", Fixtures.test("Endpoint is offline", "Decoder 2 - RX2"), true)
  T.eq("and not online", Fixtures.test("Endpoint is online", "Decoder 2 - RX2"), false)
  T.eq("decoder 1 is online", Fixtures.test("Endpoint is online", "Decoder 1 - RX1"), true)
  T.eq("and not offline", Fixtures.test("Endpoint is offline", "Decoder 1 - RX1"), false)
  T.eq("an outage reports no signal or display", {
    Fixtures.test("EVENT_ENDPOINT_SIGNAL", "Present"),
    Fixtures.test("EVENT_ENDPOINT_SIGNAL", "Absent"),
    Fixtures.test("EVENT_ENDPOINT_DISPLAY", "Connected"),
    Fixtures.test("EVENT_ENDPOINT_DISPLAY", "Disconnected"),
  }, { false, false, false, false })
end

T.section("Endpoint Online, then All Endpoints Online")
do
  Fixtures.clearFires()
  emu:setOnline("DEC", 2, true)
  Local.advance(POLL_MS)
  T.eq("in that order", fired(), { "Endpoint Online: Decoder 2", "All Endpoints Online: Decoder 2" })
  T.check("apart", smallestGap() >= GAP_MS, smallestGap())
  T.eq(
    "Offline Endpoints is back to 0 for both",
    { Fixtures.fires[1].offline, Fixtures.fires[2].offline },
    { "0", "0" }
  )
  T.eq("decoder 2 is online", Fixtures.test("Endpoint is online", "Decoder 2 - RX2"), true)
  T.eq("and not offline", Fixtures.test("Endpoint is offline", "Decoder 2 - RX2"), false)
end

T.section("Changes from one poll go out one at a time, in order, at least 250 ms apart")
do
  Fixtures.clearFires()
  emu:setOnline("ENC", 3, false)
  emu:setOnline("DEC", 1, false)
  Local.advance(POLL_MS)
  emu.encoders[1].signal = false
  emu.decoders[3].hdmi = false
  Local.advance(POLL_MS)
  T.eq("each event with its own endpoint", fired(), {
    "Encoder Signal Changed: Encoder 1",
    "Endpoint Offline: Encoder 3",
    "Endpoint Offline: Decoder 1",
    "Decoder Display Changed: Decoder 3",
  })
  T.eq("and its own state", { Fixtures.fires[1].signal, Fixtures.fires[4].display }, { "Absent", "Disconnected" })
  T.check("at least 250 ms apart", smallestGap() >= GAP_MS, smallestGap())
  T.check(
    "and no slower",
    Fixtures.fires[4].at - Fixtures.fires[1].at <= 3 * GAP_MS + 10,
    Fixtures.fires[4].at - Fixtures.fires[1].at
  )
  T.eq("with both outages counted for the first", Fixtures.fires[1].offline, "2")

  Fixtures.clearFires()
  emu:setOnline("ENC", 3, true)
  emu:setOnline("DEC", 1, true)
  emu.encoders[1].signal = true
  emu.decoders[3].hdmi = true
  Local.advance(POLL_MS)
  T.eq("the return, with All Endpoints Online last", fired(), {
    "Encoder Signal Changed: Encoder 1",
    "Endpoint Online: Encoder 3",
    "Endpoint Online: Decoder 1",
    "Decoder Display Changed: Decoder 3",
    "All Endpoints Online: Decoder 3",
  })
  T.eq("which leaves the event endpoint's state alone", Fixtures.fires[5].display, "Connected")
  T.check("apart", smallestGap() >= GAP_MS, smallestGap())
end

T.section("The signal and display conditionals hold the state their event reported")
do
  Fixtures.clearFires()
  emu.encoders[2].signal = false
  Local.advance(POLL_MS)
  T.eq("Encoder Signal Changed", Fixtures.firesOf("Encoder Signal Changed"), { "Encoder 2 Absent" })
  T.eq("absent", Fixtures.test("EVENT_ENDPOINT_SIGNAL", "Absent"), true)
  T.eq("not present", Fixtures.test("EVENT_ENDPOINT_SIGNAL", "Present"), false)
  T.eq("is not present", Fixtures.test("EVENT_ENDPOINT_SIGNAL", "Present", "NOT_EQUAL"), true)
  T.eq("an encoder has no display", {
    Fixtures.test("EVENT_ENDPOINT_DISPLAY", "Connected"),
    Fixtures.test("EVENT_ENDPOINT_DISPLAY", "Disconnected"),
  }, { false, false })
  -- Back before the next poll: what programming tests is still what the event said.
  emu.encoders[2].signal = true
  T.eq("not the live reading", Fixtures.test("EVENT_ENDPOINT_SIGNAL", "Absent"), true)
  Local.advance(POLL_MS)
  T.eq("until the next event", Fixtures.firesOf("Encoder Signal Changed"), { "Encoder 2 Absent", "Encoder 2 Present" })
  T.eq("present", Fixtures.test("EVENT_ENDPOINT_SIGNAL", "Present"), true)

  Fixtures.clearFires()
  emu.decoders[1].hdmi = false
  Local.advance(POLL_MS)
  T.eq("Decoder Display Changed", Fixtures.firesOf("Decoder Display Changed"), { "Decoder 1 Disconnected" })
  T.eq("disconnected", Fixtures.test("EVENT_ENDPOINT_DISPLAY", "Disconnected"), true)
  T.eq("is not connected", Fixtures.test("EVENT_ENDPOINT_DISPLAY", "Connected", "NOT_EQUAL"), true)
  T.eq("a decoder has no input signal", {
    Fixtures.test("EVENT_ENDPOINT_SIGNAL", "Present"),
    Fixtures.test("EVENT_ENDPOINT_SIGNAL", "Absent"),
  }, { false, false })
  emu.decoders[1].hdmi = true
  Local.advance(POLL_MS)
  T.eq(
    "connected again",
    Fixtures.firesOf("Decoder Display Changed"),
    { "Decoder 1 Disconnected", "Decoder 1 Connected" }
  )
  T.eq("connected", Fixtures.test("EVENT_ENDPOINT_DISPLAY", "Connected"), true)
end

T.section("A new endpoint joins the lists")
do
  Fixtures.clearFires()
  local blank = Fixtures.emulator({ encoders = { [4] = {} }, decoders = {} })
  emu.encoders[4] = blank.encoders[4]
  Local.advance(POLL_MS)
  T.eq("is announced by nothing", fired(), {})
  T.eq("its state is there at once", Fixtures.test("Endpoint is online", "Encoder 4 - TX4"), true)
  Local.advance(3000)
  T.contains("and it is listed", table.concat(Fixtures.listItems("Event endpoint"), ","), "Encoder 4 - TX4")
  T.eq("in every list", Fixtures.listItems("Endpoint is offline"), Fixtures.listItems("Event endpoint"))
  T.eq("among the encoders", Fixtures.listItems("Endpoint is online")[4], "Encoder 4 - TX4")
end

T.section("A renamed endpoint keeps matching")
do
  emu.decoders[2].name = "Office, Left"
  ExecuteCommand("Refresh Status", {})
  Local.advance(3000)
  T.contains(
    "listed by its new name, the comma kept out",
    table.concat(Fixtures.listItems("Event endpoint"), "|"),
    "|Decoder 2 - Office  Left|"
  )
  T.eq("the new item matches", Fixtures.test("Endpoint is online", "Decoder 2 - Office  Left"), true)
  T.eq("and so does the item programming saved before", Fixtures.test("Endpoint is online", "Decoder 2 - RX2"), true)
end

T.section("A removed endpoint leaves the lists, and its item matches nothing")
do
  Fixtures.clearFires()
  emu:remove("ENC", 4)
  Local.advance(2 * POLL_MS)
  T.eq("its outage is announced", fired(), { "Endpoint Offline: Encoder 4" })
  T.eq("offline while it is missing", Fixtures.test("Endpoint is offline", "Encoder 4 - TX4"), true)
  ExecuteCommand("LUA_ACTION", { ACTION = "Remove_Missing_Endpoints", ["Are You Sure?"] = "Yes" })
  T.excludes("gone from the lists at once", table.concat(Fixtures.listItems("Event endpoint"), ","), "Encoder 4")
  T.eq("from every list", Fixtures.listItems("Endpoint is online"), Fixtures.listItems("Event endpoint"))
  T.eq("its item is false everywhere, though it was the event endpoint", answers("Encoder 4 - TX4"), ALL_FALSE)
  T.eq("the others still answer", Fixtures.test("Endpoint is online", "Encoder 3 - TX3"), true)
end

T.section("An item that names no endpoint is false everywhere")
do
  for _, value in ipairs({ "Projector", "", "Decoder 99 - RX99", "Encoder" }) do
    T.eq("'" .. value .. "'", answers(value), ALL_FALSE)
  end
  T.eq("no VALUE at all", {
    TestCondition(Fixtures.conditional("Event endpoint").name, {}),
    TestCondition(Fixtures.conditional("Endpoint is online").name, {}),
    TestCondition(Fixtures.conditional("Endpoint is offline").name, {}),
  }, { false, false, false })
end

T.section("Controller connection")
do
  local function both()
    return {
      Fixtures.test("CONTROLLER_CONNECTED", "Connected"),
      Fixtures.test("CONTROLLER_CONNECTED", "Disconnected"),
      Fixtures.test("CONTROLLER_CONNECTED", "Connected", "NOT_EQUAL"),
    }
  end
  --- What the event endpoint conditionals hold.
  local function eventState()
    return { Fixtures.eventEndpoint(), Fixtures.test("EVENT_ENDPOINT_DISPLAY", "Disconnected") }
  end
  Fixtures.clearFires()
  emu.decoders[1].hdmi = false
  Local.advance(POLL_MS)
  T.eq("an endpoint event first", Fixtures.firesOf("Decoder Display Changed"), { "Decoder 1 Disconnected" })
  T.eq("connected", both(), { true, false, false })
  h.net.refuse = true
  h.net.current():drop()
  Local.advance(10)
  T.eq("disconnected", both(), { false, true, true })
  T.eq("Controller Disconnected fired", Fixtures.firesOf("Controller Disconnected"), { "Decoder 1" })
  T.eq("leaving the event endpoint and its state as they were", eventState(), { "Decoder 1", true })
  h.net.refuse = false
  Local.advance(10 * 1000)
  T.eq("connected again", both(), { true, false, false })
  T.eq("Controller Connected fired", Fixtures.firesOf("Controller Connected"), { "Decoder 1" })
  T.eq("leaving them too", eventState(), { "Decoder 1", true })
  emu.decoders[1].hdmi = true
  Local.advance(POLL_MS + 1000)
end

T.section("Endpoint Offline Alert, per endpoint, with repeats")
do
  --- The recorded fires of one event about one endpoint.
  local function firesAbout(event, endpoint)
    local list = {}
    for _, fire in ipairs(Fixtures.fires) do
      if fire.event == event and fire.endpoint == endpoint then
        list[#list + 1] = fire
      end
    end
    return list
  end
  Fixtures.clearFires()
  emu:setOnline("DEC", 3, false)
  Local.advance(2 * POLL_MS)
  emu:setOnline("ENC", 2, false)
  Local.advance(2 * POLL_MS)
  T.eq("both outages announced", Fixtures.firesOf("Endpoint Offline"), { "Decoder 3", "Encoder 2" })
  Local.advance(5 * MINUTE_MS)
  T.eq("an alert for each", Fixtures.firesOf("Endpoint Offline Alert"), { "Decoder 3", "Encoder 2" })
  -- An outage is timed from its first missed poll, one poll before it was
  -- announced; alerts are checked at every poll.
  for _, endpoint in ipairs({ "Decoder 3", "Encoder 2" }) do
    local offlineAt = firesAbout("Endpoint Offline", endpoint)[1].at
    local after = firesAbout("Endpoint Offline Alert", endpoint)[1].at - offlineAt
    T.check(
      endpoint .. ": five minutes after its first missed poll",
      math.abs(after - (5 * MINUTE_MS - POLL_MS)) <= 1000,
      after
    )
  end
  local dec3, enc2 =
    firesAbout("Endpoint Offline Alert", "Decoder 3")[1], firesAbout("Endpoint Offline Alert", "Encoder 2")[1]
  T.check("each on its own clock", enc2.at - dec3.at >= POLL_MS, enc2.at - dec3.at)

  Properties["Offline Alert Repeat (Minutes)"] = "10"
  Local.advance(10 * MINUTE_MS + POLL_MS)
  T.eq(
    "repeated for each",
    Fixtures.firesOf("Endpoint Offline Alert"),
    { "Decoder 3", "Encoder 2", "Decoder 3", "Encoder 2" }
  )
  for _, endpoint in ipairs({ "Decoder 3", "Encoder 2" }) do
    local alerts = firesAbout("Endpoint Offline Alert", endpoint)
    local after = alerts[2].at - alerts[1].at
    T.check(
      endpoint .. ": ten minutes after the last",
      after >= 10 * MINUTE_MS and after <= 10 * MINUTE_MS + POLL_MS + 1000,
      after
    )
  end
  Local.advance(10 * MINUTE_MS)
  T.eq("and ten minutes on, again", #Fixtures.firesOf("Endpoint Offline Alert"), 6)
  T.check("apart", smallestGap() >= GAP_MS, smallestGap())
  Properties["Offline Alert Repeat (Minutes)"] = "0"
  Local.advance(30 * MINUTE_MS)
  T.eq("and no more once the repeat is off", #Fixtures.firesOf("Endpoint Offline Alert"), 6)

  Fixtures.clearFires()
  emu:setOnline("DEC", 3, true)
  emu:setOnline("ENC", 2, true)
  Local.advance(POLL_MS)
  T.eq("both back", fired(), {
    "Endpoint Online: Encoder 2",
    "Endpoint Online: Decoder 3",
    "All Endpoints Online: Decoder 3",
  })
  Properties["Offline Alert Repeat (Minutes)"] = "10"
  Local.advance(30 * MINUTE_MS)
  T.eq("and no alert after", Fixtures.firesOf("Endpoint Offline Alert"), {})
  Properties["Offline Alert Repeat (Minutes)"] = "0"
end

T.finish()
