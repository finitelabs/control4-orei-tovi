-- Pins how the driver behaves on a large system, where every library write
-- saves a whole table and adding an endpoint's bindings takes time on a
-- controller:
--   * discovery adds endpoints' bindings one per tick, so a room selection made
--     meanwhile still goes out at once;
--   * the programming surface is written a fixed number of times however many
--     endpoints are found: the conditionals when the driver starts and once more
--     when the discovery's names are in, a variable only when it changes, and no
--     dynamic events at all. Only the bindings are written per endpoint, once
--     for each binding added;
--   * a quiet poll writes nothing; a change to an endpoint's health is written
--     once, in the poll that finds it, and is in storage when that poll is over,
--     before any detail reply; an alert the health check fires between polls is
--     in storage when the health check is over;
--   * a detail sweep writes the endpoints once, when it is over, and not at all
--     when no detail changed;
--   * Remove Missing Endpoints writes the endpoints at once, so a reload right
--     after does not bring a removed endpoint back;
--   * when the controller is slow to answer, the conditionals' lists still list
--     every endpoint within ten seconds of discovery, and are rebuilt no more
--     than once every ten seconds while the names come in;
--   * No Source on every decoder is sent one decoder at a time, so the command
--     queue does not overflow, and IR and serial asked meanwhile wait for no more
--     than eight of its commands.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_scale.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local

local SIZE = 32
local POLL_MS = 10 * 1000
local MINUTE_MS = 60 * 1000

--- Writes per persist key, and when each Endpoints write happened.
local writes, endpointWrites = {}, {}
local realPersistSet = C4.PersistSetValue
C4.PersistSetValue = function(self, key, value, encrypted)
  writes[key] = (writes[key] or 0) + 1
  if key == "Endpoints" then
    endpointWrites[#endpointWrites + 1] = Local.now()
  end
  return realPersistSet(self, key, value, encrypted)
end

--- Forgets the writes counted so far.
local function resetWrites()
  writes, endpointWrites = {}, {}
end

--- The Endpoints table as storage holds it.
local function stored()
  ShimPersistLand()
  return Deserialize(C4:PersistGetValue("Endpoints")) or {}
end

local encoders, decoders = {}, {}
for i = 1, SIZE do
  encoders[i] = {}
  decoders[i] = { source = i }
end
local h = Fixtures.boot({ connect = false, emulator = { encoders = encoders, decoders = decoders } })
local emu = h.emu

--- Advances in small steps until a condition holds, for up to two minutes.
--- @param condition fun(): boolean The condition.
--- @return boolean held Whether it held.
local function advanceUntil(condition)
  for _ = 1, 12000 do
    if condition() then
      return true
    end
    Local.advance(10)
  end
  return false
end

--- Advances in small steps until the first status reply has been applied.
local function advanceToDiscovery()
  return advanceUntil(function()
    return Properties["Endpoints"] ~= nil and Properties["Endpoints"]:match("^%d+ encoders") ~= nil
  end)
end

T.section("Discovery is paced")
do
  T.truthy("first status applied", advanceToDiscovery())
  T.eq("summary counts everything at once", Properties["Endpoints"], "32 encoders, 32 decoders")
  T.falsy("last decoder not registered yet", Fixtures.bindingId("Decoder 32 IR"))

  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1004", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  Local.advance(100)
  T.eq("a selection during discovery goes out", emu.decoders[1].routes.video, 5)
  T.falsy("while registration is still running", Fixtures.bindingId("Decoder 32 IR"))
end

T.section("Discovery writes the programming surface a fixed number of times")
do
  Local.advance(5000)
  T.truthy("last decoder IR binding", Fixtures.bindingId("Decoder 32 IR"))
  T.truthy("last decoder serial binding", Fixtures.bindingId("Decoder 32 RS-232"))
  T.eq("every endpoint listed", #Fixtures.listItems("Endpoint is online"), 2 * SIZE)
  T.eq("no dynamic events", writes["Events"], nil)
  -- Three when the driver starts, and three when the discovery's lists are built,
  -- not three per endpoint.
  T.eq("conditionals written twice each", writes["Conditionals"], 6)
  T.eq("variables written when one changes", writes["Values"], 3)
  T.eq("bindings written once per binding added", writes["ConnectionBindings"], 2 * 2 * SIZE)
  T.eq("endpoints written by the first poll and the first detail sweep", writes["Endpoints"], 2)
end

T.section("A quiet poll writes nothing")
do
  resetWrites()
  -- Three polls, each with its one background detail, and a health check.
  Local.advance(3 * POLL_MS)
  T.eq("nothing at all", writes, {})
end

T.section("An outage is written once, in the poll that finds it")
do
  resetWrites()
  -- Details answer three seconds late, so nothing but the poll itself can have
  -- written the outage by the time it is reported.
  emu.answerDelayMs, emu.statusDelayMs = 3000, 0
  emu:setOnline("DEC", 7, false)
  Local.advance(POLL_MS)
  T.eq("a first miss is not written", writes, {})
  T.truthy(
    "the outage is reported",
    advanceUntil(function()
      return Variables["Offline Endpoints"] == "1"
    end)
  )
  T.eq("the confirming poll writes the endpoints once", writes["Endpoints"], 1)
  T.eq("and Offline Endpoints", writes["Values"], 1)
  T.eq("and the event it queued", writes["Announcements"], 1)
  T.eq("which storage already holds", Select(stored(), "DEC:7", "online"), false)
  T.truthy("with when it began", Select(stored(), "DEC:7", "offlineSince"))
  emu.answerDelayMs, emu.statusDelayMs = 0, nil
  Local.advance(5000)
  resetWrites()
  Local.advance(3 * POLL_MS)
  T.eq("and nothing while it lasts", writes, {})
end

T.section("An alert is written once, with the poll that fires it")
do
  resetWrites()
  Fixtures.clearFires()
  Local.advance(5 * MINUTE_MS)
  T.eq("alert fired", Fixtures.firesOf("Endpoint Offline Alert"), { "Decoder 7" })
  T.eq("one write in five minutes", #endpointWrites, 1)
  T.check(
    "made as it fired",
    math.abs(endpointWrites[1] - Fixtures.fires[1].at) <= 1000,
    endpointWrites[1] - Fixtures.fires[1].at
  )
  T.eq("storage counts the alert", Select(stored(), "DEC:7", "alerts"), 1)
  resetWrites()
  emu:setOnline("DEC", 7, true)
  Local.advance(POLL_MS)
  T.eq("the return writes the endpoints once", writes["Endpoints"], 1)
  T.eq("storage has it online", Select(stored(), "DEC:7", "online"), true)
end

T.section("A detail sweep writes once, when it is over")
do
  for id = 1, SIZE do
    emu.encoders[id].name = "Source " .. id
    emu.decoders[id].name = "Display " .. id
  end
  resetWrites()
  ExecuteCommand("Refresh Status", {})
  Local.advance(5000)
  T.eq("every new name in one write", writes["Endpoints"], 1)
  T.eq("which storage holds", { Select(stored(), "ENC:1", "name"), Select(stored(), "DEC:32", "name") }, {
    "Source 1",
    "Display 32",
  })
  T.eq("the lists rebuilt once", writes["Conditionals"], 3)
  T.contains("with the new names", table.concat(Fixtures.listItems("Event endpoint"), ","), "Decoder 32 - Display 32")
  resetWrites()
  ExecuteCommand("Refresh Status", {})
  Local.advance(5000)
  T.eq("a sweep that changes nothing writes nothing", writes, {})
end

--- How many status polls the controller has answered.
local function statusPolls()
  local polls = 0
  for _, command in ipairs(emu.log) do
    if command == "TOV GET STATUS" then
      polls = polls + 1
    end
  end
  return polls
end

T.section("An alert the health check fires is written by the health check")
do
  Properties["Offline Alert (Minutes)"] = "1"
  emu:setOnline("DEC", 9, false)
  Local.advance(2 * POLL_MS)
  T.eq("the outage is reported", Variables["Offline Endpoints"], "1")
  -- Five minutes to the next poll: until then, only the health check runs.
  Properties["Poll Interval (Seconds)"] = "300"
  OnPropertyChanged("Poll Interval (Seconds)")
  local polls = statusPolls()
  resetWrites()
  Fixtures.clearFires()
  T.truthy(
    "the alert fires",
    advanceUntil(function()
      return #Fixtures.firesOf("Endpoint Offline Alert") > 0
    end)
  )
  T.eq("for decoder 9", Fixtures.firesOf("Endpoint Offline Alert"), { "Decoder 9" })
  T.eq("with no poll since", statusPolls(), polls)
  T.eq("storage counts it", Select(stored(), "DEC:9", "alerts"), 1)
  T.eq("in one write", #endpointWrites, 1)
  Properties["Poll Interval (Seconds)"] = "10"
  OnPropertyChanged("Poll Interval (Seconds)")
  Properties["Offline Alert (Minutes)"] = "5"
  emu:setOnline("DEC", 9, true)
  Local.advance(POLL_MS + 1000)
  T.eq("back", Variables["Offline Endpoints"], "0")
end

T.section("Remove Missing Endpoints is written at once")
do
  emu:remove("ENC", 32)
  Local.advance(2 * POLL_MS)
  T.eq("missing", Variables["Offline Endpoints"], "1")
  resetWrites()
  ExecuteCommand("LUA_ACTION", { ACTION = "Remove_Missing_Endpoints", ["Are You Sure?"] = "Yes" })
  T.eq("the endpoints are written once", writes["Endpoints"], 1)
  T.eq("without it", Select(stored(), "ENC:32"), nil)
  -- A reload straight after, before any poll.
  OnDriverDestroyed()
  Local.clearTimers()
  T.unload("^lib%.", "^tovi%.", "^constants$")
  ShimUpdateDriver()
  h.net.restore()
  h = Fixtures.boot({ connect = false, emu = emu })
  T.excludes("it does not come back", table.concat(Fixtures.listItems("Endpoint is online"), ","), "Encoder 32")
  T.eq("among the others", #Fixtures.listItems("Endpoint is online"), 2 * SIZE - 1)
  T.falsy("nor do its connections", Fixtures.bindingId("Encoder 32 IR"))
end

T.section("On a slow controller the lists fill while the names are still being read")
do
  Fixtures.remove(h)
  resetWrites()
  h = Fixtures.boot({ connect = false, emulator = { encoders = encoders, decoders = decoders, answerDelayMs = 300 } })
  emu = h.emu
  T.truthy("first status applied", advanceToDiscovery())
  local discovered = Local.now()
  Local.advance(10 * 1000 + 500)
  local items = table.concat(Fixtures.listItems("Endpoint is online"), ",")
  T.eq("every endpoint is listed within ten seconds", #Fixtures.listItems("Endpoint is online"), 2 * SIZE)
  T.contains("the first by name", items, "Encoder 1 - TX1")
  T.excludes("though the last name is still to be read", items, "Decoder 32 - RX32")
  T.truthy(
    "listed by name once it is",
    advanceUntil(function()
      return table.concat(Fixtures.listItems("Endpoint is online"), ","):find("Decoder 32 - RX32", 1, true) ~= nil
    end)
  )
  local elapsed = Local.now() - discovered
  T.check(
    "rebuilt no more than once each ten seconds meanwhile",
    writes["Conditionals"] <= 3 * (1 + math.ceil(elapsed / 10000)),
    { writes = writes["Conditionals"], elapsedMs = elapsed }
  )
end

T.section("No Source on every decoder is sent a decoder at a time")
do
  -- Each decoder on a whole route takes seven commands: more than the queue
  -- holds for this many at once.
  Fixtures.remove(h)
  local many = {}
  for i = 1, 64 do
    many[i] = { source = (i - 1) % SIZE + 1 }
  end
  h = Fixtures.boot({ connect = false, emulator = { encoders = encoders, decoders = many } })
  emu = h.emu
  T.truthy("first status applied", advanceToDiscovery())
  Local.advance(MINUTE_MS)
  local log = require("lib.logging")
  log:setLogMode("Print")
  local _, _, output = T.capture(function()
    ExecuteCommand("Route", { Decoder = "All Decoders", Encoder = "No Source", Signal = "Video" })
    Local.advance(MINUTE_MS)
  end)
  log:setLogMode("")
  T.excludes("the command queue does not fill", output, "queue is full")
  local wrong = {}
  for i = 1, 64 do
    local r, route = emu.decoders[i].routes, (i - 1) % SIZE + 1
    if r.video ~= 0 or r.audio ~= route or r.usb ~= route then
      wrong[#wrong + 1] = i
    end
  end
  T.eq("every decoder's video has no source, and the rest stay", wrong, {})
end

T.section("Routing every decoder leaves IR and serial asked meanwhile their turn")
do
  ExecuteCommand("Route", { Decoder = "All Decoders", Encoder = "Encoder 1 - TX1", Signal = "Video" })
  Local.advance(MINUTE_MS)
  local from = #emu.log
  ExecuteCommand("Route", { Decoder = "All Decoders", Encoder = "No Source", Signal = "Video" })
  Local.advance(20)
  local asked = #emu.log
  ExecuteCommand("Send IR", { Endpoint = "Decoder 2 - RX2", ["Pronto Code"] = "0000 006D 0000 0001 0157 00AC" })
  ExecuteCommand("Send Serial", { Endpoint = "Decoder 3 - RX3", Format = "Text", Data = "PWR?\\r" })
  Local.advance(MINUTE_MS)
  local switches, irAt, serialAt = 0, nil, nil
  for index = from + 1, #emu.log do
    local line = emu.log[index]
    if line:find(" SWITCH ", 1, true) then
      switches = switches + (index > asked and 1 or 0)
    elseif line:find(" IR SEND ", 1, true) then
      irAt = irAt or switches
    elseif line:match("^TOV SET DEC 003 GUEST$") then
      serialAt = serialAt or switches
    end
  end
  T.check("the job sends a command for each decoder", #emu.log - from >= 64, #emu.log - from)
  -- Eight queued after them, and the rest of the decoder's own two, already in the queue.
  T.check("IR waits for eight more of them at most", irAt and irAt <= 9, irAt)
  T.check("and so does serial", serialAt and serialAt <= 9, serialAt)
end

T.finish()
