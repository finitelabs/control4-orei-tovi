-- The programming surface and the endpoint events behind it: one fixed set of variables, events and conditionals
-- for any driver size, when Endpoint Offline, Endpoint Online, Endpoint Offline Alert and All Endpoints Online fire,
-- and how their queue behaves on a large system. Each part boots its own driver against the ToVi emulator and
-- removes it before the next, and clears the fires recorded before it, which Fixtures.remove keeps.
--
-- Run from the driver root:
--   make test
-- or:
--   ./test/run_test.sh test_driver_programming.lua

local T = require("testlib")

require("c4_shim")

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
do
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
    T.eq(
      "until the next event",
      Fixtures.firesOf("Encoder Signal Changed"),
      { "Encoder 2 Absent", "Encoder 2 Present" }
    )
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
  Fixtures.remove(h)
end

-- Pins endpoint health monitoring, which programming relies on to power-cycle a
-- PoE switch port when a decoder drops off the network:
--   * one bad poll never reports an endpoint offline (two in a row do), and a
--     reading taken between polls, on a connect or by Refresh Status, is not one;
--   * a controller whose network was down lists every endpoint offline for a
--     while once it is back: one it finds again within two polls of the connect
--     fires nothing, and one that is gone fires Endpoint Offline at the second;
--   * Endpoint Offline / Endpoint Online / Endpoint Offline Alert fire on
--     transitions only, each naming its endpoint, and the alert fires once per
--     outage unless a repeat interval is set;
--   * an outage is timed from the first missed poll;
--   * an endpoint the driver itself rebooted does not raise alarms, unless it is
--     still offline when the grace period ends: then it is announced, and its
--     alert has not been used up;
--   * an encoder's source that drops its signal to read a copied EDID fires
--     Encoder Signal Changed twice, and nothing else;
--   * a driver reload neither re-announces nor forgets an outage, re-reads signal
--     and display without firing their events, fetches every endpoint's detail
--     again at once, and destroying the driver does not announce a controller
--     disconnect;
--   * the online and offline conditionals read live state, and missing endpoints
--     can be cleaned up.
do
  local Fixtures = require("tovi_fixtures")
  Fixtures.clearFires()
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

  T.section("An EDID copy whose source drops its signal to read it")
  do
    -- Sent straight after a poll, so that the next falls while the signal is gone.
    local from = #emu.log
    repeat
      Local.advance(100)
    until table.concat(emu.log, "|", from + 1):find("TOV GET STATUS", 1, true)
    Fixtures.clearFires()
    ExecuteCommand("Copy EDID", { Encoder = "Encoder 2 - TX2", Decoder = "Decoder 1 - RX1" })
    Local.advance(POLL_MS)
    T.eq("the encoder has the EDID", { emu.encoders[1].edid, emu.encoders[2].edid }, { "DF000", "CP001" })
    T.eq("its signal is lost", Fixtures.firesOf("Encoder Signal Changed"), { "Encoder 2 Absent" })
    T.contains("as the report shows", Fixtures.reportLine("Encoder 2"), "signal no")
    Local.advance(2 * POLL_MS)
    T.eq("and found again", Fixtures.firesOf("Encoder Signal Changed"), { "Encoder 2 Absent", "Encoder 2 Present" })
    T.eq("with no other event", #Fixtures.fires, 2)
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
    T.eq("nor one that every endpoint is online", Fixtures.firesOf("All Endpoints Online"), {})
    T.eq("nor an offline event once the grace ends", Fixtures.firesOf("Endpoint Offline"), {})
    T.eq("nor an alert", Fixtures.firesOf("Endpoint Offline Alert"), {})
  end

  T.section("An endpoint the driver rebooted raises no alarms when it reboots as a controller's did")
  do
    -- Offline from 12 s after the command to 44 s, as a decoder on firmware 1.10.01 was.
    emu.rebootMs = Fixtures.REBOOT_MS
    Fixtures.clearFires()
    ExecuteCommand("Reboot Endpoint", { Endpoint = "Decoder 3 - RX3" })
    Local.advance(42 * 1000)
    T.eq(
      "the conditional reads offline while it is down",
      Fixtures.test("Endpoint is offline", "Decoder 3 - RX3"),
      true
    )
    Local.advance(2000 + POLL_MS)
    T.eq("and online once it is back", Fixtures.test("Endpoint is online", "Decoder 3 - RX3"), true)
    Local.advance(4 * MINUTE_MS)
    T.eq(
      "with no offline or online event",
      { count("Endpoint Offline", "Decoder 3"), count("Endpoint Online", "Decoder 3") },
      { 0, 0 }
    )
    T.eq("nor an alert", Fixtures.firesOf("Endpoint Offline Alert"), {})
    T.eq("nor one that every endpoint is online", Fixtures.firesOf("All Endpoints Online"), {})
    emu.rebootMs = nil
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
    T.eq(
      "once each",
      { count("Endpoint Offline", "Decoder 3"), count("Endpoint Offline Alert", "Decoder 3") },
      { 1, 1 }
    )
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

  --- Takes the controller off the network and waits for the driver to reconnect. It
  --- then lists every endpoint offline for `ms` after the connect.
  local function networkOutage(ms)
    h.net.refuse = true
    h.net.current():drop()
    Local.advance(25 * 1000)
    h.net.refuse = false
    emu:networkReturned(math.huge)
    local waited = 0
    while Variables["Controller Online"] ~= "1" and waited < 60 * 1000 do
      Local.advance(100)
      waited = waited + 100
    end
    emu:networkReturned(ms)
  end

  --- The endpoint events fired since the fires were cleared.
  local function endpointFires()
    local fired = {}
    for _, fire in ipairs(Fixtures.fires) do
      if not fire.event:match("^Controller ") then
        fired[#fired + 1] = fire.event .. ": " .. tostring(fire.endpoint)
      end
    end
    return fired
  end

  T.section("The controller's network returns, and it finds its endpoints a while later")
  do
    -- The connect falls anywhere between two ticks of the poll timer: on the bench
    -- it was 0.3 s ahead of one.
    for second = 0, 9 do
      local ms = second % 2 == 0 and 9700 or 19000
      Local.advance(1000)
      Fixtures.clearFires()
      networkOutage(ms)
      Local.advance(3 * POLL_MS)
      T.eq(string.format("found after %d ms, %d s into a poll: no event", ms, second), endpointFires(), {})
    end
    Fixtures.clearFires()
    emu.unresponsive = true
    Local.advance(POLL_MS)
    emu.unresponsive = false
    networkOutage(11000)
    Local.advance(3 * POLL_MS)
    T.eq("nor when the connection was lost with a poll unanswered", endpointFires(), {})
    T.eq("and every endpoint is online", Variables["Offline Endpoints"], "0")
  end

  T.section("An outage too short to lose the connection")
  do
    for second = 18, 32 do
      Local.advance(1000)
      Fixtures.clearFires()
      emu:cutNetwork()
      Local.advance(second * 1000)
      emu:restoreNetwork(14000)
      Local.advance(5 * POLL_MS)
      T.eq(string.format("back after %d s: no event", second), Fixtures.fires, {})
    end
    emu:cutNetwork()
    Local.advance(20 * 1000)
    emu:setOnline("DEC", 2, false)
    emu:restoreNetwork(9700)
    Local.advance(5 * POLL_MS)
    T.eq("one that is gone after it is reported", endpointFires(), { "Endpoint Offline: Decoder 2" })
    emu:setOnline("DEC", 2, true)
    Local.advance(2 * POLL_MS)
  end

  T.section("A bad poll, one with no answer, and another bad one")
  do
    local polls = 0
    local handle = emu.handle
    emu.handle = function(self, line, ...)
      polls = polls + (line == "TOV GET STATUS" and 1 or 0)
      return handle(self, line, ...)
    end
    Fixtures.clearFires()
    emu:setOnline("DEC", 2, false)
    Local.advance(POLL_MS)
    T.eq("one bad poll", polls, 1)
    -- Past the unanswered poll and the status the session then asks for, so that
    -- the next one answered is a poll.
    emu.unresponsive = true
    Local.advance(POLL_MS + 23 * 1000)
    emu.unresponsive = false
    polls = 0
    for _ = 1, 400 do
      if polls == 0 then
        Local.advance(100)
      end
    end
    Local.advance(1000)
    T.eq("another", polls, 1)
    emu:setOnline("DEC", 2, true)
    emu.handle = handle
    Local.advance(3 * POLL_MS)
    T.eq("are not two in a row", endpointFires(), {})
  end

  T.section("The controller's network returns, and an endpoint does not")
  do
    Fixtures.clearFires()
    emu:setOnline("DEC", 2, false)
    networkOutage(9700)
    Local.advance(POLL_MS + 5000)
    T.eq("nothing at the first poll after the connect", endpointFires(), {})
    Local.advance(5500)
    T.eq("Endpoint Offline at the second, for it alone", endpointFires(), { "Endpoint Offline: Decoder 2" })
    Local.advance(5 * MINUTE_MS - 2 * POLL_MS - 5000)
    T.eq("no alert yet", Fixtures.firesOf("Endpoint Offline Alert"), {})
    Local.advance(POLL_MS + 5000)
    T.eq("its alert comes five minutes after the connect", Fixtures.firesOf("Endpoint Offline Alert"), { "Decoder 2" })
    T.eq("and each event once", #endpointFires(), 2)
    emu:setOnline("DEC", 2, true)
    Local.advance(POLL_MS)
  end

  T.section("A status that takes longer than a poll still counts")
  do
    Fixtures.clearFires()
    emu:setOnline("DEC", 2, false)
    emu.statusDelayMs = 12 * 1000
    networkOutage(0)
    Local.advance(34 * 1000)
    T.eq("offline at the second answer", Fixtures.firesOf("Endpoint Offline"), { "Decoder 2" })
    emu.statusDelayMs = nil
    emu:setOnline("DEC", 2, true)
    Local.advance(4 * POLL_MS)
    T.eq("and back", Fixtures.firesOf("Endpoint Online"), { "Decoder 2" })
  end

  T.section("Refresh Status is not a poll")
  do
    Fixtures.clearFires()
    emu:setOnline("DEC", 2, false)
    Local.advance(POLL_MS)
    ExecuteCommand("Refresh Status", {})
    Local.advance(500)
    ExecuteCommand("Refresh Status", {})
    Local.advance(500)
    emu:setOnline("DEC", 2, true)
    Local.advance(2 * POLL_MS)
    T.eq("one bad poll and two refreshes are no outage", endpointFires(), {})
  end

  T.section("An endpoint the driver rebooted, and a network outage meanwhile")
  do
    Fixtures.clearFires()
    ExecuteCommand("Reboot Endpoint", { Endpoint = "Decoder 3 - RX3" })
    Local.advance(500)
    emu:setOnline("DEC", 3, false)
    networkOutage(9700)
    Local.advance(3 * POLL_MS)
    T.eq("it is offline", Fixtures.test("Endpoint is offline", "Decoder 3 - RX3"), true)
    T.eq("with nothing fired while the grace lasts", endpointFires(), {})
    emu:setOnline("DEC", 3, true)
    Local.advance(4 * MINUTE_MS)
    T.eq(
      "nor once it is back",
      { count("Endpoint Offline", "Decoder 3"), count("Endpoint Online", "Decoder 3") },
      { 0, 0 }
    )
    T.eq("nor an alert", Fixtures.firesOf("Endpoint Offline Alert"), {})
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
  Fixtures.remove(h)
end

-- Pins that the programming surface is one fixed set: the same variables, events,
-- and conditionals for 3 encoders and 3 decoders as for every driver size fully
-- populated (so 64+64 and 128+128 among them), and for endpoints beyond the
-- size, both once discovery is over and after every endpoint event has fired.
-- Only the conditionals' lists and the IR and RS-232 bindings grow with the
-- endpoints.
do
  local Fixtures = require("tovi_fixtures")
  Fixtures.clearFires()
  local Local = Fixtures.Local
  local JSON = require("JSON")

  local file = assert(io.open(Fixtures.DRIVER_XML, "r"))
  local xml = file:read("*a")
  file:close()
  local staticEvents, staticConditionals = {}, {}
  for name in (xml:match("<events>(.-)</events>") or ""):gmatch("<name>(.-)</name>") do
    staticEvents[#staticEvents + 1] = name
  end
  for name in (xml:match("<conditionals>(.-)</conditionals>") or ""):gmatch("<name>(.-)</name>") do
    staticConditionals[#staticConditionals + 1] = name
  end

  file = assert(io.open(Fixtures.VARIANTS, "r"))
  local variants = JSON:decode(file:read("*a")).variants
  file:close()

  --- What a dealer can program against, as counts and names.
  local function surface()
    local variables, dynamic = {}, {}
    for name in pairs(Variables) do
      variables[#variables + 1] = name
    end
    table.sort(variables)
    for _, conditional in pairs(GetConditionals()) do
      dynamic[#dynamic + 1] = conditional.condition_statement
    end
    table.sort(dynamic)
    return {
      variables = table.concat(variables, "|"),
      events = #staticEvents + TableLength(ShimEvents()),
      conditionals = #staticConditionals + #dynamic,
      dynamic = table.concat(dynamic, "|"),
    }
  end

  --- The endpoint events, each of which must have fired before the surface is measured again.
  local ENDPOINT_EVENTS = {
    "Endpoint Offline",
    "Endpoint Online",
    "Endpoint Offline Alert",
    "Encoder Signal Changed",
    "Decoder Display Changed",
    "All Endpoints Online",
  }

  --- Adds the driver at one size to a system of this many endpoints, waits for its
  --- discovery, and measures it; then has endpoints go offline long enough for an
  --- alert and come back, and a signal and a display go and come back, and
  --- measures it again.
  --- @param size { encoders: integer, decoders: integer } The driver size.
  --- @param encoders integer The encoder count.
  --- @param decoders integer The decoder count.
  --- @return table surface The surface once discovery is over.
  --- @return table changed The surface after the changes.
  --- @return string[] missed Endpoint events that did not fire during the changes.
  --- @return integer listed Items in the "Endpoint is online" list.
  --- @return integer bound Dynamic bindings.
  local function install(size, encoders, decoders)
    local endpoints = { encoders = {}, decoders = {} }
    for id = 1, encoders do
      endpoints.encoders[id] = {}
    end
    for id = 1, decoders do
      endpoints.decoders[id] = { source = (id - 1) % encoders + 1 }
    end
    local h = Fixtures.boot({
      avSize = size,
      emulator = endpoints,
      properties = { ["IP Address"] = "192.168.6.100", ["Offline Alert (Minutes)"] = "1" },
    })
    -- Bindings are added one per 20 ms tick, and the lists 2 s after the last name.
    Local.advance((encoders + decoders) * 40 + 5000)
    local measured = surface()
    local listed = #Fixtures.listItems("Endpoint is online")
    local bound = TableLength(ShimDynamicBindings())

    local emu = h.emu
    Fixtures.clearFires()
    emu:setOnline("ENC", 1, false)
    emu:setOnline("DEC", 1, false)
    emu.encoders[2].signal = false
    emu.decoders[2].hdmi = false
    -- Two polls to report the outage, and a minute from the first for its alert.
    Local.advance(100 * 1000)
    emu:setOnline("ENC", 1, true)
    emu:setOnline("DEC", 1, true)
    emu.encoders[2].signal = true
    emu.decoders[2].hdmi = true
    Local.advance(30 * 1000)
    local changed = surface()
    local missed = {}
    for _, event in ipairs(ENDPOINT_EVENTS) do
      if #Fixtures.firesOf(event) == 0 then
        missed[#missed + 1] = event
      end
    end
    Fixtures.remove(h)
    return measured, changed, missed, listed, bound
  end

  local baseline, changed, missed, listed, bound = install({ encoders = 64, decoders = 64 }, 3, 3)

  T.section("The surface at 3 encoders and 3 decoders")
  do
    T.eq("two variables", baseline.variables, "Controller Online|Offline Endpoints")
    T.eq("eight events, all in driver.xml", { baseline.events, #staticEvents }, { 8, 8 })
    T.eq("six conditionals", baseline.conditionals, 6)
    T.eq(
      "three of them listing the endpoints",
      baseline.dynamic,
      "Endpoint is offline|Endpoint is online|Event endpoint"
    )
    T.eq("which are all listed", listed, 6)
    T.eq("each with IR and RS-232", bound, 12)
    T.eq("every endpoint event fired during the changes", missed, {})
    T.eq("which left the surface as it was", changed, baseline)
  end

  T.section("The same surface at every driver size, fully populated, before and after the changes")
  for _, variant in ipairs(variants) do
    local encoders, decoders = tonumber(variant.ENCODERS), tonumber(variant.DECODERS)
    local measured, after, unfired, items, bindings =
      install({ encoders = encoders, decoders = decoders }, encoders, decoders)
    T.eq(variant.SIZE .. ": the same variables, events, and conditionals", measured, baseline)
    T.eq(variant.SIZE .. ": every endpoint event fired", unfired, {})
    T.eq(variant.SIZE .. ": and the same after them", after, baseline)
    T.eq(variant.SIZE .. ": every endpoint listed", items, encoders + decoders)
    T.eq(variant.SIZE .. ": and bound", bindings, 2 * (encoders + decoders))
  end

  T.section("Endpoints beyond the size change nothing either")
  do
    local measured, after, unfired, items = install({ encoders = 4, decoders = 4 }, 8, 8)
    T.eq("4x4 with 8 encoders and 8 decoders", measured, baseline)
    T.eq("every endpoint event fired", unfired, {})
    T.eq("and the same after them", after, baseline)
    T.eq("all of them listed", items, 16)
  end
end

-- Pins how queued endpoint events behave on a system large enough that a burst
-- of them outlasts a poll (48 endpoints: twelve seconds of events, polls ten
-- seconds apart), and on one large enough that offline alerts come faster than
-- the queue can fire them (256 endpoints offline, alert repeat one minute):
--   * an event fires only while its endpoint is in the state the event reports:
--     an endpoint back online before its Endpoint Offline or Endpoint Offline
--     Alert has fired withdraws that event, and its return is not announced
--     when its outage never was; a signal or display that changes back before
--     its event fires withdraws it; All Endpoints Online waits for an endpoint
--     that drops again while the returns before it fire;
--   * an endpoint has at most one alert waiting, so repeats cannot build a
--     backlog;
--   * Remove Missing Endpoints withdraws the events about the endpoints it
--     removes, and the event endpoint with them;
--   * a reload while events are queued fires each one that had not fired, once,
--     in order, and none that had, All Endpoints Online included.
do
  local Fixtures = require("tovi_fixtures")
  Fixtures.clearFires()
  local Local = Fixtures.Local
  local recordedFireEvent = C4.FireEvent

  local POLL_MS = 10 * 1000
  local MINUTE_MS = 60 * 1000
  local SIZE = 24

  local encoders, decoders = {}, {}
  for id = 1, SIZE do
    encoders[id] = {}
    decoders[id] = { source = id }
  end
  local h = Fixtures.boot({ emulator = { encoders = encoders, decoders = decoders } })
  local emu = h.emu
  Local.advance(5000)

  --- Every endpoint, in the order a poll's changes are announced.
  local ALL = {}
  for _, word in ipairs({ "Encoder", "Decoder" }) do
    for id = 1, SIZE do
      ALL[#ALL + 1] = word .. " " .. id
    end
  end

  --- Takes every endpoint offline or back.
  local function setAll(online)
    for id = 1, SIZE do
      emu:setOnline("ENC", id, online)
      emu:setOnline("DEC", id, online)
    end
  end

  --- Advances in small steps until an event has fired this many times.
  local function advanceUntil(event, times)
    for _ = 1, 100000 do
      if #Fixtures.firesOf(event) >= times then
        return true
      end
      Local.advance(10)
    end
    return false
  end

  --- The endpoints of an event's recorded fires that did not read as expected.
  local function readAs(event, online)
    local wrong = {}
    for _, fire in ipairs(Fixtures.fires) do
      if fire.event == event and fire.online ~= online then
        wrong[#wrong + 1] = tostring(fire.endpoint)
      end
    end
    return wrong
  end

  --- Every endpoint but one, in order.
  local function allBut(label)
    local list = {}
    for _, endpoint in ipairs(ALL) do
      if endpoint ~= label then
        list[#list + 1] = endpoint
      end
    end
    return list
  end

  --- A reload over the same storage: the driver is destroyed and loaded again.
  local function reload()
    OnDriverDestroyed()
    Local.clearTimers()
    T.unload("^lib%.", "^tovi%.", "^constants$")
    ShimUpdateDriver()
    h.net.restore()
    h = Fixtures.boot({ emu = emu })
  end

  T.section("An endpoint back before its Endpoint Offline fires is announced by neither event")
  do
    Fixtures.clearFires()
    setAll(false)
    T.truthy("the outages go out", advanceUntil("Endpoint Offline", 1))
    -- Decoder 24's event is the last of 48, after the next poll.
    emu:setOnline("DEC", SIZE, true)
    Local.advance(20 * 1000)
    T.eq("its Endpoint Offline is withdrawn", Fixtures.firesOf("Endpoint Offline"), allBut("Decoder 24"))
    T.eq("and its return is not announced", Fixtures.firesOf("Endpoint Online"), {})
    T.eq("each fired while its endpoint was offline", readAs("Endpoint Offline", false), {})
    T.eq("Decoder 24 is online", Fixtures.test("Endpoint is online", "Decoder 24"), true)
    T.eq("and not counted", Variables["Offline Endpoints"], tostring(2 * SIZE - 1))
  end

  T.section("An alert whose endpoint is back before it fires is withdrawn")
  do
    Properties["Offline Alert (Minutes)"] = "1"
    Fixtures.clearFires()
    T.truthy("the alerts go out", advanceUntil("Endpoint Offline Alert", 1))
    -- Alerts go out encoders first, each by number, so Decoder 23's is the last of 47.
    emu:setOnline("DEC", SIZE - 1, true)
    Local.advance(20 * 1000)
    local alerts = Fixtures.firesOf("Endpoint Offline Alert")
    T.eq("one alert for each endpoint still offline", #alerts, 2 * SIZE - 2)
    T.excludes("none for Decoder 23", "|" .. table.concat(alerts, "|") .. "|", "|Decoder 23|")
    T.eq("each fired while its endpoint was offline", readAs("Endpoint Offline Alert", false), {})
    T.eq("Decoder 23's return is announced", Fixtures.firesOf("Endpoint Online"), { "Decoder 23" })
    T.eq("while it is online", readAs("Endpoint Online", true), {})
  end

  T.section("The rest come back: each announced, then All Endpoints Online, and no alert after")
  do
    Properties["Offline Alert Repeat (Minutes)"] = "1"
    Fixtures.clearFires()
    setAll(true)
    Local.advance(POLL_MS + 15 * 1000)
    local online = Fixtures.firesOf("Endpoint Online")
    T.eq("an Endpoint Online for each that was announced offline", #online, 2 * SIZE - 2)
    T.eq("each fired while its endpoint was online", readAs("Endpoint Online", true), {})
    T.eq("All Endpoints Online, last", Fixtures.fires[#Fixtures.fires].event, "All Endpoints Online")
    T.eq("once", #Fixtures.firesOf("All Endpoints Online"), 1)
    T.eq("no alert behind the returns", Fixtures.firesOf("Endpoint Offline Alert"), {})
    Local.advance(5 * MINUTE_MS)
    T.eq("nor later", Fixtures.firesOf("Endpoint Offline Alert"), {})
    Properties["Offline Alert (Minutes)"] = "5"
    Properties["Offline Alert Repeat (Minutes)"] = "0"
  end

  T.section("A signal or display that changes back before its event fires is announced by neither")
  do
    Fixtures.clearFires()
    for id = 1, SIZE do
      emu.encoders[id].signal = false
      emu.decoders[id].hdmi = false
    end
    T.truthy("the changes go out", advanceUntil("Encoder Signal Changed", 1))
    -- Decoder 24's event is the last of 48, after the next poll.
    emu.decoders[SIZE].hdmi = true
    Local.advance(20 * 1000)
    T.eq("every signal", #Fixtures.firesOf("Encoder Signal Changed"), SIZE)
    local displays = Fixtures.firesOf("Decoder Display Changed")
    T.eq("every display but Decoder 24's", #displays, SIZE - 1)
    T.excludes("which is withdrawn", "|" .. table.concat(displays, "|") .. "|", "|Decoder 24 ")
    for id = 1, SIZE do
      emu.encoders[id].signal = true
      emu.decoders[id].hdmi = true
    end
    Local.advance(POLL_MS + 15 * 1000)
    displays = Fixtures.firesOf("Decoder Display Changed")
    T.eq("and when the rest come back, it is not announced back either", #displays, 2 * (SIZE - 1))
    T.excludes("not at all", "|" .. table.concat(displays, "|") .. "|", "|Decoder 24 ")
  end

  T.section("A burst is written once, and each event's turn as it fires")
  do
    local writes = {}
    local realPersistSet = C4.PersistSetValue
    C4.PersistSetValue = function(self, key, value, encrypted)
      writes[key] = (writes[key] or 0) + 1
      return realPersistSet(self, key, value, encrypted)
    end
    Fixtures.clearFires()
    setAll(false)
    T.truthy("the outages go out", advanceUntil("Endpoint Offline", 1))
    T.eq("the queued events, with the outages they report", { writes["Announcements"], writes["Endpoints"] }, { 1, 1 })
    ShimPersistLand()
    local stored = Deserialize(C4:PersistGetValue("Announcements")) or {}
    T.eq("all of them", #stored, 2 * SIZE)
    T.truthy("the burst is over", advanceUntil("Endpoint Offline", 2 * SIZE))
    T.eq("one small write for each event that fired", writes["Announced"], 2 * SIZE)
    T.eq("and the queue is not written again", writes["Announcements"], 1)
    C4.PersistSetValue = realPersistSet
  end

  T.section("A reload once every event has fired fires none again")
  do
    Fixtures.clearFires()
    reload()
    Local.advance(30 * 1000)
    T.eq("nothing about the endpoints", Fixtures.firesOf("Endpoint Offline"), {})
    T.eq("which are still offline", Fixtures.test("Endpoint is offline", "Decoder 1 - RX1"), true)
  end

  T.section("A reload in the middle of a burst of returns fires the rest, once each")
  do
    Fixtures.clearFires()
    setAll(true)
    T.truthy("the returns go out", advanceUntil("Endpoint Online", 4))
    reload()
    Local.advance(30 * 1000)
    T.eq("an Endpoint Online for every endpoint, in order", Fixtures.firesOf("Endpoint Online"), ALL)
    T.eq("each while it was online", readAs("Endpoint Online", true), {})
    T.eq("then All Endpoints Online, once", Fixtures.firesOf("All Endpoints Online"), { "Decoder 24" })
    T.eq("last", Fixtures.fires[#Fixtures.fires].event, "All Endpoints Online")
  end

  T.section("A reload in the middle of a burst of outages fires the rest, once each")
  do
    Fixtures.clearFires()
    setAll(false)
    T.truthy("the outages go out", advanceUntil("Endpoint Offline", 5))
    reload()
    Local.advance(30 * 1000)
    T.eq("an Endpoint Offline for every endpoint, in order", Fixtures.firesOf("Endpoint Offline"), ALL)
    T.eq("each while it was offline", readAs("Endpoint Offline", false), {})
    setAll(true)
    Local.advance(POLL_MS + 15 * 1000)
    T.eq("and their returns", #Fixtures.firesOf("Endpoint Online"), 2 * SIZE)
  end

  T.section("Remove Missing Endpoints forgets an event endpoint it removes")
  do
    Fixtures.clearFires()
    emu.decoders[1].hdmi = false
    T.truthy("a display goes", advanceUntil("Decoder Display Changed", 1))
    T.eq("which the conditional reports", Fixtures.test("EVENT_ENDPOINT_DISPLAY", "Disconnected"), true)
    emu:remove("DEC", 1)
    -- One poll: missing, and not yet offline.
    Local.advance(POLL_MS)
    ExecuteCommand("LUA_ACTION", { ACTION = "Remove_Missing_Endpoints", ["Are You Sure?"] = "Yes" })
    T.eq("removed", Fixtures.test("Endpoint is offline", "Decoder 1"), false)
    T.eq("so no state is reported", {
      Fixtures.test("EVENT_ENDPOINT_SIGNAL", "Present"),
      Fixtures.test("EVENT_ENDPOINT_SIGNAL", "Absent"),
      Fixtures.test("EVENT_ENDPOINT_DISPLAY", "Connected"),
      Fixtures.test("EVENT_ENDPOINT_DISPLAY", "Disconnected"),
    }, { false, false, false, false })
  end

  --- The recorded fires as "event: endpoint", leaving out the connection's.
  local function endpointFires()
    local fired = {}
    for _, fire in ipairs(Fixtures.fires) do
      if fire.event ~= "Controller Connected" then
        fired[#fired + 1] = fire.event .. ": " .. tostring(fire.endpoint)
      end
    end
    return fired
  end

  T.section("Remove Missing Endpoints withdraws the events about what it removes")
  do
    Fixtures.clearFires()
    for id = 1, SIZE / 2 do
      emu:remove("ENC", id)
    end
    T.truthy("the first outage goes out", advanceUntil("Endpoint Offline", 1))
    ExecuteCommand("LUA_ACTION", { ACTION = "Remove_Missing_Endpoints", ["Are You Sure?"] = "Yes" })
    Local.advance(30 * 1000)
    T.eq("only the outage that had fired, then all endpoints online", endpointFires(), {
      "Endpoint Offline: Encoder 1",
      "All Endpoints Online: nil",
    })
  end

  T.section("And a reload straight after fires none of them either")
  do
    Fixtures.clearFires()
    for id = SIZE / 2 + 1, SIZE do
      emu:remove("ENC", id)
    end
    T.truthy("the first outage goes out", advanceUntil("Endpoint Offline", 1))
    ExecuteCommand("LUA_ACTION", { ACTION = "Remove_Missing_Endpoints", ["Are You Sure?"] = "Yes" })
    reload()
    Local.advance(30 * 1000)
    T.eq("only the outage that had fired, then all endpoints online", endpointFires(), {
      "Endpoint Offline: Encoder 13",
      "All Endpoints Online: nil",
    })
  end

  --- Every endpoint of the large system online or offline.
  local function setMany(online)
    for id = 1, 128 do
      emu:setOnline("ENC", id, online)
      emu:setOnline("DEC", id, online)
    end
  end

  --- How many times each event fired, from the first of one event on.
  local function countFrom(fires, first)
    local counts, counting = {}, false
    for _, name in ipairs(fires) do
      counting = counting or name == first
      if counting then
        counts[name] = (counts[name] or 0) + 1
      end
    end
    return counts
  end

  -- Recording what programming reads costs 256 conditionals per event on the
  -- large system, so its events are recorded by name only.
  local fires = {}

  T.section("With more offline alerts due than the queue can fire, an endpoint has one waiting at a time")
  do
    Fixtures.remove(h)
    local many = { encoders = {}, decoders = {} }
    for id = 1, 128 do
      many.encoders[id] = {}
      many.decoders[id] = { source = id }
    end
    h = Fixtures.boot({ avSize = { encoders = 128, decoders = 128 }, emulator = many })
    emu = h.emu
    Local.advance(256 * 40 + 5000)
    C4.FireEvent = function(_, name)
      fires[#fires + 1] = name
    end
    Properties["Offline Alert (Minutes)"] = "1"
    Properties["Offline Alert Repeat (Minutes)"] = "1"
    setMany(false)
    local twice, most = {}, 0
    for _ = 1, 6 * MINUTE_MS / POLL_MS do
      Local.advance(POLL_MS)
      ShimPersistLand()
      local waiting = {}
      for _, item in ipairs(Deserialize(C4:PersistGetValue("Announcements")) or {}) do
        if item.event == "Endpoint Offline Alert" then
          local key = tostring(item.kind) .. " " .. tostring(item.id)
          if waiting[key] then
            twice[#twice + 1] = key
          end
          waiting[key] = true
        end
      end
      most = math.max(most, TableLength(waiting))
    end
    T.check("alerts kept coming", (countFrom(fires, "Endpoint Offline Alert")["Endpoint Offline Alert"] or 0) > 4 * 240)
    T.check("more of them waiting at once than the queue fires in a minute", most > 240, most)
    T.eq("but never two for one endpoint", twice, {})
    Properties["Offline Alert (Minutes)"] = "5"
    Properties["Offline Alert Repeat (Minutes)"] = "0"
    fires = {}
    setMany(true)
    Local.advance(POLL_MS + 2 * MINUTE_MS)
    T.eq(
      "from the first return on, only the returns fire",
      countFrom(fires, "Endpoint Online"),
      { ["Endpoint Online"] = 256, ["All Endpoints Online"] = 1 }
    )
  end

  T.section("All Endpoints Online waits for an endpoint that drops again while the returns fire")
  do
    setMany(false)
    Local.advance(2 * POLL_MS + 70 * 1000)
    fires = {}
    setMany(true)
    -- The returns take a minute to fire; Decoder 128's is the last of them.
    Local.advance(POLL_MS)
    emu:setOnline("DEC", 128, false)
    Local.advance(2 * MINUTE_MS)
    T.eq(
      "its return is withdrawn, and so is All Endpoints Online",
      countFrom(fires, "Endpoint Online"),
      { ["Endpoint Online"] = 255 }
    )
    T.eq("and it is still offline", Variables["Offline Endpoints"], "1")
    emu:setOnline("DEC", 128, true)
    Local.advance(POLL_MS + 1000)
    T.eq("when it is back", { fires[#fires - 1], fires[#fires] }, { "Endpoint Online", "All Endpoints Online" })
    T.eq("All Endpoints Online fires once", countFrom(fires, "Endpoint Online")["All Endpoints Online"], 1)
  end

  T.section("A signal that changes back behind a long burst is announced by neither")
  do
    setMany(false)
    Local.advance(2 * POLL_MS + 70 * 1000)
    fires = {}
    setMany(true)
    Local.advance(POLL_MS)
    -- Queued behind a minute of returns, and back by the poll after.
    emu.encoders[1].signal = false
    Local.advance(POLL_MS)
    emu.encoders[1].signal = true
    Local.advance(2 * MINUTE_MS)
    T.eq(
      "only the returns fire",
      countFrom(fires, "Endpoint Online"),
      { ["Endpoint Online"] = 256, ["All Endpoints Online"] = 1 }
    )
  end
  C4.FireEvent = recordedFireEvent
end

T.finish()
