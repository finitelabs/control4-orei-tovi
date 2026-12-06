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
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_event_queue.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local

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

T.finish()
