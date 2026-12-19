-- Pins how the driver turns AV switch proxy messages into TOV routing commands,
-- and controller state back into proxy notifications, against the in-process
-- ToVi emulator:
--   * discovery creates per-endpoint bindings, and the first poll
--     tells the proxy the current routes;
--   * SET_INPUT honors the requested legs, Audio Follows Video, and the
--     "... Follows Video" extras, and rapid selections coalesce and report only
--     the newest;
--   * room off waits out the proxy's spurious DISCONNECT_OUTPUT after a selection,
--     acts on every leg the proxy disconnects, turns the decoder output off, and
--     the next selection turns it back on, even one that arrives while the off is
--     still in flight, or after a driver reload;
--   * decoders in video-wall mode are left alone, and one the controller kept out
--     of it is still switched;
--   * each programming command for an endpoint's routes or settings sends the line
--     the controller accepts for it, and only that;
--   * routes are read from each decoder's detail block: the From column is its
--     whole route, which a signal pinned on its own does not follow, and a change
--     there has the decoder's detail read;
--   * a route to every decoder that an offline one refuses is made for the others;
--   * No Source clears the whole route too, once the signals that stay are pinned
--     where they are, and All Signals routes the whole decoder;
--   * an old source the controller lists again after a route is not reported;
--   * an endpoint's detail is read whatever its name is.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_routing.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local
local log = require("lib.logging")

local h = Fixtures.boot({
  emulator = {
    encoders = { [1] = { name = "Apple TV" }, [2] = { name = "Cable" }, [3] = { signal = false } },
    decoders = {
      [1] = { source = 1, name = "Living Room", wall = 1 },
      [2] = { name = "Kitchen" },
      [4] = { mode = "VW", wall = 2 },
    },
  },
})
local emu = h.emu

local function ioc()
  local list = {}
  for _, message in ipairs(Local.proxyMessages("INPUT_OUTPUT_CHANGED")) do
    list[#list + 1] = string.format(
      "%s>%s %s",
      message.params.INPUT,
      message.params.OUTPUT,
      message.params.VIDEO == "True" and "V" or "A"
    )
  end
  return table.concat(list, ", ")
end

local function setInput(params)
  ReceivedFromProxy(5001, "SET_INPUT", params)
end

local SIGNALS = { "VIDEO", "AUDIO", "IR", "RS232", "USB", "CEC" }

--- Puts a decoder on a whole route with no pins, as a switch made elsewhere
--- would, and has the driver read it.
local function wholeRoute(id, encoder)
  for _, signal in ipairs(SIGNALS) do
    emu:switch(id, 0, signal)
  end
  emu:switch(id, encoder, "ALL")
  -- For some seconds after a route of its own the driver keeps the sources it knows.
  Local.advance(16000)
  ExecuteCommand("LUA_ACTION", { ACTION = "Refresh_Status" })
  Local.advance(2000)
end

--- The SWITCH commands the controller has been sent since a point in its log.
local function switchesSince(from)
  local sent = {}
  for i = from + 1, #emu.log do
    if emu.log[i]:find(" SWITCH ", 1, true) then
      sent[#sent + 1] = emu.log[i]
    end
  end
  return sent
end

--- A decoder's sources, in the order of its >>Sel row.
local function selected(id)
  local r = emu.decoders[id].routes
  return { r.video, r.audio, r.ir, r.serial, r.usb, r.cec }
end

T.section("Discovery")
do
  T.eq("status", Properties["Driver Status"], "Connected")
  T.eq("endpoints summary", Properties["Endpoints"], "3 encoders, 3 decoders")
  T.eq("firmware", Properties["Controller Firmware"], "1.10.03(L)")
  T.truthy("controller connected event", Local.fired("Controller Connected"))
  T.truthy("decoder IR binding", Fixtures.bindingId("Decoder 1 IR"))
  T.truthy("decoder serial binding", Fixtures.bindingId("Decoder 1 RS-232"))
  T.truthy("encoder IR binding", Fixtures.bindingId("Encoder 3 IR"))
  T.eq("bindings are IR_OUT providers", ShimDynamicBindings()[Fixtures.bindingId("Decoder 2 IR")].class, "IR_OUT")
  T.eq("online", Fixtures.test("Endpoint is online", "Decoder 1 - Living Room"), true)
  T.eq("source reported", Local.source(1), "1")
  T.contains("signal read", Fixtures.reportLine("Encoder 3"), "signal no")
  T.eq("controller online variable", Variables["Controller Online"], "1")
  T.contains("current video route reported", ioc(), "1000>2000 V")
  T.contains("unrouted decoder reported as no input", ioc(), "-1>2001 V")
  T.contains("audio route reported from detail", ioc(), "1000>2000 A")
  T.contains("names fetched", table.concat(emu.log, "|"), "TOV GET DEC 001 STATUS")
end

T.section("SET_INPUT video leg with Audio Follows Video")
do
  Local.resetRecords()
  setInput({ INPUT = "1001", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
  T.eq("video routed", emu.decoders[2].routes.video, 2)
  T.eq("audio followed", emu.decoders[2].routes.audio, 2)
  T.eq("usb untouched", emu.decoders[2].routes.usb, 0)
  T.contains("video notified", ioc(), "1001>2001 V")
  T.contains("audio notified", ioc(), "1001>2001 A")
  T.eq("source reported", Local.source(2), "2")
end

T.section("SET_INPUT audio-only leg")
do
  Local.resetRecords()
  Local.advance(2000)
  setInput({ INPUT = "1000", OUTPUT = "2001", VIDEO = "False", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(500)
  T.eq("audio routed", emu.decoders[2].routes.audio, 1)
  T.eq("video kept", emu.decoders[2].routes.video, 2)
end

T.section("Follows Video extras and Audio Follows Video off")
do
  Properties["USB Follows Video"] = "Yes"
  Properties["IR Follows Video"] = "Yes"
  Properties["Audio Follows Video"] = "No"
  Local.advance(2000)
  setInput({ INPUT = "1002", OUTPUT = "2000", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
  T.eq("video", emu.decoders[1].routes.video, 3)
  T.eq("usb followed", emu.decoders[1].routes.usb, 3)
  T.eq("ir followed", emu.decoders[1].routes.ir, 3)
  T.eq("audio did not follow", emu.decoders[1].routes.audio, 1)
  Properties["USB Follows Video"] = "No"
  Properties["IR Follows Video"] = "No"
  Properties["Audio Follows Video"] = "Yes"
end

T.section("Rapid selections coalesce to the newest")
do
  Local.advance(2000)
  local before = #emu.log
  -- Hold the controller busy so the selections queue behind a poll.
  emu.unresponsive = true
  ExecuteCommand("Refresh Status", {})
  emu.unresponsive = false
  Local.resetRecords()
  setInput({ INPUT = "1000", OUTPUT = "2000", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  setInput({ INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  setInput({ INPUT = "1002", OUTPUT = "2000", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(30000)
  local switches = 0
  for i = before + 1, #emu.log do
    if emu.log[i]:match("SET DEC 001 SWITCH %d+ VIDEO") then
      switches = switches + 1
    end
  end
  T.eq("newest selection won", emu.decoders[1].routes.video, 3)
  T.check("queued selections collapsed", switches <= 2, switches .. " video switches sent")
  T.excludes("a replaced selection is never reported", ioc(), "1001>2000")
  T.contains("the newest is (video was already on encoder 3)", ioc(), "1002>2000 A")
  T.eq("source reported", Local.source(1), "3")
end

T.section("CEC Follows Video")
do
  emu:switch(1, 0, "CEC")
  Local.advance(2000)
  local routes = emu.decoders[1].routes
  local others = { routes.ir, routes.serial, routes.usb }
  setInput({ INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
  T.eq("at No it stays where it was", { routes.video, routes.cec }, { 2, 1 })
  Properties["CEC Follows Video"] = "Yes"
  setInput({ INPUT = "1002", OUTPUT = "2000", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
  T.eq("at Yes it goes where video goes", { routes.video, routes.cec }, { 3, 3 })
  T.eq("and takes no other signal along", { routes.ir, routes.serial, routes.usb }, others)
  Properties["CEC Follows Video"] = "No"
end

T.section("Room off")
do
  Local.resetRecords()
  setInput({ INPUT = "1000", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  -- The proxy's spurious disconnect right after a selection is ignored.
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("spurious disconnect ignored", emu.decoders[2].output, true)

  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(1000)
  T.eq("room off waits", emu.decoders[2].output, true)
  Local.advance(1000)
  T.eq("decoder output turned off", emu.decoders[2].output, false)
  T.eq("route kept", emu.decoders[2].routes.video, 1)

  setInput({ INPUT = "1001", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
  T.eq("selection turns the output back on", emu.decoders[2].output, true)
  T.eq("and routes", emu.decoders[2].routes.video, 2)
end

T.section("Room off cancelled by a quick room on")
do
  Local.advance(3000)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(500)
  ReceivedFromProxy(5001, "CONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("output stayed on", emu.decoders[2].output, true)
end

T.section("A selection while room off is in flight turns the output back on")
do
  Local.advance(3000)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  -- Slow replies keep the output-off command in flight when the selection arrives.
  h.net.latencyMs = 1000
  Local.advance(2050)
  T.eq("output off sent", emu.decoders[2].output, false)
  setInput({ INPUT = "1000", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(5000)
  h.net.latencyMs = 5
  T.eq("output on", emu.decoders[2].output, true)
end

T.section("Room off arrives one leg at a time")
do
  -- The proxy switches video and audio separately, so it disconnects them separately.
  Local.advance(3000)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(200)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "False", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("the video leg still turns the output off", emu.decoders[2].output, false)

  Properties["Room Off Action"] = "Disconnect Source"
  setInput({ INPUT = "1000", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("routed again", { emu.decoders[2].routes.video, emu.decoders[2].routes.audio }, { 1, 1 })
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(200)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "False", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("both legs are unrouted", { emu.decoders[2].routes.video, emu.decoders[2].routes.audio }, { 0, 0 })

  -- A reconnect calls off every leg that was waiting, not only the last.
  setInput({ INPUT = "1000", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(3000)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(200)
  ReceivedFromProxy(5001, "CONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(3000)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "False", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("a cancelled leg does not come back with a later one", emu.decoders[2].routes.video, 1)
  -- So does a selection.
  setInput({ INPUT = "1000", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(3000)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(200)
  setInput({ INPUT = "1000", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(3000)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "False", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("nor one cancelled by a selection", emu.decoders[2].routes.video, 1)

  Properties["Room Off Action"] = "Turn Off Decoder Output"
  setInput({ INPUT = "1000", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(3000)
  -- A leg that has had its room off is not carried into the next one.
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(2000)
  ExecuteCommand("Decoder Output", { Decoder = "Decoder 2 - Kitchen", State = "On" })
  Local.advance(500)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "False", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("a leg that has run is not repeated by a later one", emu.decoders[2].output, true)
end

T.section("Room off: Disconnect Source")
do
  Properties["Room Off Action"] = "Disconnect Source"
  Local.resetRecords()
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(2000)
  T.eq("video unrouted", emu.decoders[2].routes.video, 0)
  T.eq("audio unrouted", emu.decoders[2].routes.audio, 0)
  T.contains("proxy told no input", ioc(), "-1>2001 V")
  Properties["Room Off Action"] = "Leave Connected"
  setInput({ INPUT = "1000", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(3000)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("Leave Connected leaves it", emu.decoders[2].routes.video, 1)
  Properties["Room Off Action"] = "Turn Off Decoder Output"
end

T.section("Video wall decoders are not switched")
do
  local before = emu.decoders[4].routes.video
  setInput({ INPUT = "1001", OUTPUT = "2003", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
  T.eq("untouched", emu.decoders[4].routes.video, before)

  -- Room off does not take a wall tile's source away either, since no selection
  -- would give it back.
  emu:switch(4, 2, "ALL")
  Properties["Room Off Action"] = "Disconnect Source"
  Local.advance(3000)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2003", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(200)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2003", VIDEO = "False", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("its source stays", { emu.decoders[4].routes.video, emu.decoders[4].routes.audio }, { 2, 2 })
  -- Its output can be turned off, and the next selection turns it back on.
  Properties["Room Off Action"] = "Turn Off Decoder Output"
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2003", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("output off", emu.decoders[4].output, false)
  setInput({ INPUT = "1001", OUTPUT = "2003", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
  T.eq("and back on with the next selection", emu.decoders[4].output, true)
  T.eq("which still does not switch it", emu.decoders[4].routes.video, 2)
end

T.section("Programming output and mode changes count at once")
do
  Local.advance(3000)
  ExecuteCommand("Decoder Output", { Decoder = "Decoder 2 - Kitchen", State = "Off" })
  Local.advance(500)
  T.eq("output off", emu.decoders[2].output, false)
  setInput({ INPUT = "1000", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
  T.eq("the next selection turns it back on, before any poll", emu.decoders[2].output, true)

  ExecuteCommand("Decoder Mode", { Decoder = "Decoder 1 - Living Room", Mode = "Video Wall" })
  Local.advance(500)
  local before = emu.decoders[1].routes.video
  setInput({ INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
  T.eq("a decoder just put in video-wall mode is left alone", emu.decoders[1].routes.video, before)
  ExecuteCommand("Decoder Mode", { Decoder = "Decoder 1 - Living Room", Mode = "Matrix" })
  Local.advance(500)
  setInput({ INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
  T.eq("and switched again once back in matrix mode", emu.decoders[1].routes.video, 2)
end

T.section("A video wall preset takes its decoders out of room switching")
do
  ExecuteCommand("Apply Video Wall Preset", { Wall = "1", Preset = "1" })
  Local.advance(500)
  local line = Fixtures.reportLine("Decoder 1")
  T.contains("the driver sees the mode at once", line, "mode VW")
  T.contains("and the wall's source", line, "video from 1, audio from 1")
  log:setLogMode("Print")
  local from = #emu.log
  local _, _, output = T.capture(function()
    setInput({ INPUT = "1002", OUTPUT = "2000", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
    Local.advance(500)
  end)
  log:setLogMode("")
  T.excludes("a selection does not switch one", table.concat(emu.log, "|", from + 1), "SWITCH")
  T.contains("and the log says why", output, "Decoder 1 is in video wall mode; not switching it")
  T.excludes("with nothing refused", output, "failed")
  ExecuteCommand("Decoder Mode", { Decoder = "Decoder 1 - Living Room", Mode = "Matrix" })
  Local.advance(500)
  setInput({ INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
  T.contains("in matrix mode it is switched", Fixtures.reportLine("Decoder 1"), "video from 2")
  ExecuteCommand("Decoder Mode", { Decoder = "Decoder 1 - Living Room", Mode = "Video Wall" })
  Local.advance(500)
  T.contains("and back in the wall it is on the wall's source", Fixtures.reportLine("Decoder 1"), "video from 1")
  ExecuteCommand("Decoder Mode", { Decoder = "Decoder 1 - Living Room", Mode = "Matrix" })
  Local.advance(500)
  setInput({ INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
end

T.section("A decoder the controller would not put in video-wall mode is still switched")
do
  setInput({ INPUT = "1001", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
  -- Decoder 2 is in no wall, so the controller refuses the mode.
  local from = #emu.log
  ExecuteCommand("Decoder Mode", { Decoder = "Decoder 2 - Kitchen", Mode = "Video Wall" })
  Local.advance(500)
  T.contains("it was asked", table.concat(emu.log, "|", from + 1), "TOV SET DEC 002 MODE VW")
  T.contains("the driver still has it in matrix mode", Fixtures.reportLine("Decoder 2"), "mode MX")
  setInput({ INPUT = "1002", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(500)
  T.eq("and the next selection switches it, before any poll", emu.decoders[2].routes.video, 3)
end

T.section("Unknown connections and other bindings")
do
  local before = #emu.log
  setInput({ INPUT = "5000", OUTPUT = "2000", VIDEO = "True" })
  ReceivedFromProxy(17, "SET_INPUT", { INPUT = "1000", OUTPUT = "2000", VIDEO = "True" })
  Local.advance(500)
  local switches = 0
  for i = before + 1, #emu.log do
    if emu.log[i]:find("SWITCH", 1, true) then
      switches = switches + 1
    end
  end
  T.eq("nothing routed", switches, 0)
end

T.section("Programming routes")
do
  Local.resetRecords()
  ExecuteCommand("Route", { Decoder = "Decoder 1 - Living Room", Encoder = "Encoder 2 - Cable", Signal = "USB" })
  Local.advance(500)
  T.eq("usb breakaway", emu.decoders[1].routes.usb, 2)
  ExecuteCommand("Route", { Decoder = "All Decoders", Encoder = "No Source", Signal = "Video" })
  Local.advance(500)
  T.eq("broadcast unroute 1", emu.decoders[1].routes.video, 0)
  T.eq("broadcast unroute 2", emu.decoders[2].routes.video, 0)
  T.contains("broadcast notified", ioc(), "-1>2000 V")
  T.eq("decoder list", GetCommandParamList("Route", "Decoder"), {
    "All Decoders",
    "Decoder 1 - Living Room",
    "Decoder 2 - Kitchen",
    "Decoder 4 - RX4",
  })
  T.eq("encoder list", GetCommandParamList("Route", "Encoder"), {
    "No Source",
    "Encoder 1 - Apple TV",
    "Encoder 2 - Cable",
    "Encoder 3 - TX3",
  })
end

T.section("A route to every decoder while one is offline")
do
  emu:setOnline("DEC", 2, false)
  Local.resetRecords()
  local inWall = emu.decoders[4].routes.video
  log:setLogMode("Print")
  local _, _, output = T.capture(function()
    ExecuteCommand("Route", { Decoder = "All Decoders", Encoder = "Encoder 3 - TX3", Signal = "Video" })
    Local.advance(500)
  end)
  log:setLogMode("")
  T.eq("reaches the others", emu.decoders[1].routes.video, 3)
  T.eq("but one in a video wall, which keeps its source", emu.decoders[4].routes.video, inWall)
  T.excludes("as Control4 is told", ioc(), "1002>2003 V")
  T.contains("and Control4 hears of it at once", ioc(), "1002>2000 V")
  T.contains("as for the one that takes it when it is back", ioc(), "1002>2001 V")
  T.excludes("it is no failure", output, "failed")
  T.contains("and the log names the offline one", output, "Decoder 002 is offline.")
  emu:setOnline("DEC", 2, true)
  Local.advance(1000)

  -- Decoder 4 is in a video wall, which refuses every route.
  local from = #emu.log
  log:setLogMode("Print")
  _, _, output = T.capture(function()
    ExecuteCommand("Save Routing Preset", { Preset = "5" })
    ExecuteCommand("Route", { Decoder = "All Decoders", Encoder = "No Source", Signal = "Video" })
    Local.advance(2000)
    ExecuteCommand("Recall Routing Preset", { Preset = "5" })
    Local.advance(2000)
    ExecuteCommand("Route", { Decoder = "All Decoders", Encoder = "No Source", Signal = "Video" })
    Local.advance(2000)
  end)
  log:setLogMode("")
  T.excludes("No Source and a preset leave a wall decoder out", table.concat(emu.log, "|", from + 1), "DEC 004 SWITCH")
  T.contains("and say so", output, "Decoder 4 is in video wall mode; not switching it")
  T.excludes("with nothing refused", output, "failed")
  T.eq("while the others follow", emu.decoders[1].routes.video, 0)
end

T.section("Routing presets")
do
  ExecuteCommand(
    "Route",
    { Decoder = "Decoder 1 - Living Room", Encoder = "Encoder 2 - Cable", Signal = "Video and Audio" }
  )
  ExecuteCommand("Route", { Decoder = "Decoder 2 - Kitchen", Encoder = "Encoder 3 - TX3", Signal = "Video and Audio" })
  Local.advance(500)
  ExecuteCommand("Save Routing Preset", { Preset = "7" })
  ExecuteCommand("Route", { Decoder = "All Decoders", Encoder = "Encoder 1 - Apple TV", Signal = "All Signals" })
  Local.advance(500)
  T.eq("changed", emu.decoders[1].routes.video, 1)
  ExecuteCommand("Recall Routing Preset", { Preset = "7" })
  Local.advance(500)
  T.eq("recalled decoder 1", { emu.decoders[1].routes.video, emu.decoders[1].routes.audio }, { 2, 2 })
  T.eq("recalled decoder 2", { emu.decoders[2].routes.video, emu.decoders[2].routes.audio }, { 3, 3 })
end

T.section("Programming endpoint settings")
do
  log:setLogMode("Print")
  local _, _, output = T.capture(function()
    ExecuteCommand("Decoder Resolution", { Decoder = "Decoder 2 - Kitchen", Resolution = "2160p60" })
    ExecuteCommand("Decoder Mute", { Decoder = "Decoder 2 - Kitchen", State = "On" })
    ExecuteCommand("Decoder On Screen ID", { Decoder = "Decoder 2 - Kitchen", State = "Off" })
    ExecuteCommand("Encoder Audio Input", { Encoder = "Encoder 2 - Cable", Input = "Analog" })
    ExecuteCommand("Copy EDID", { Encoder = "Encoder 2 - Cable", Decoder = "Decoder 2 - Kitchen" })
    ExecuteCommand("Set Relay", { Endpoint = "Decoder 2 - Kitchen", Relay = "1", State = "Closed" })
    ExecuteCommand("Set IO Output", { Endpoint = "Encoder 2 - Cable", IO = "2", Level = "High" })
    ExecuteCommand("Set Controller GPIO", { GPIO = "1", Level = "High" })
    ExecuteCommand("Apply Video Wall Preset", { Wall = "2", Preset = "1" })
    ExecuteCommand("Identify Endpoint", { Endpoint = "Decoder 2 - Kitchen" })
    Local.advance(1000)
  end)
  log:setLogMode("")
  T.excludes("the controller refuses none of them", output, "failed")
  T.eq("the resolution is set", emu.decoders[2].resolution, 8)
  T.eq("the output is muted", emu.decoders[2].mute, true)
  T.eq("the audio input is selected", emu.encoders[2].audioInput, "ANA")
  local sent = table.concat(emu.log, "|")
  T.contains("the EDID is copied from the decoder to the encoder", sent, "TOV SET ENC 002 EDID COPY 002")
  T.contains("and the controller's own GPIO is driven", sent, "TOV SET GPIO 01 LEVEL High")
end

T.section("What each programming command sends")
do
  --- The SET lines a command has the controller sent, with the replies it gave them.
  local function sent(name, params)
    local from = #emu.log
    log:setLogMode("Print")
    local _, _, output = T.capture(function()
      ExecuteCommand(name, params)
      Local.advance(500)
    end)
    log:setLogMode("")
    local lines = {}
    for i = from + 1, #emu.log do
      if emu.log[i]:find("TOV SET", 1, true) then
        lines[#lines + 1] = emu.log[i]
      end
    end
    if output:find("failed", 1, true) then
      lines[#lines + 1] = output
    end
    return lines
  end
  local ROOM, KITCHEN = "Decoder 1 - Living Room", "Decoder 2 - Kitchen"
  local APPLE_TV, CABLE = "Encoder 1 - Apple TV", "Encoder 2 - Cable"
  for _, case in ipairs({
    { "Route", { Decoder = ROOM, Encoder = CABLE, Signal = "IR" }, "TOV SET DEC 001 SWITCH 002 IR" },
    { "Route", { Decoder = ROOM, Encoder = CABLE, Signal = "RS-232" }, "TOV SET DEC 001 SWITCH 002 RS232" },
    { "Route", { Decoder = ROOM, Encoder = CABLE, Signal = "CEC" }, "TOV SET DEC 001 SWITCH 002 CEC" },
    { "Copy EDID", { Encoder = APPLE_TV, Decoder = KITCHEN }, "TOV SET ENC 001 EDID COPY 002" },
    { "Copy EDID", { Encoder = CABLE, Decoder = ROOM }, "TOV SET ENC 002 EDID COPY 001" },
    { "Encoder Audio Input", { Encoder = CABLE, Input = "Analog" }, "TOV SET ENC 002 AUDIO INPUT ANA" },
    { "Encoder Audio Input", { Encoder = CABLE, Input = "HDMI" }, "TOV SET ENC 002 AUDIO INPUT HDMI" },
    { "Decoder Mute", { Decoder = KITCHEN, State = "On" }, "TOV SET DEC 002 OUTPUT MUTE ON" },
    { "Decoder Mute", { Decoder = KITCHEN, State = "Off" }, "TOV SET DEC 002 OUTPUT MUTE OFF" },
    { "Decoder On Screen ID", { Decoder = KITCHEN, State = "On" }, "TOV SET DEC 002 OUTPUT OSD ON" },
    { "Decoder On Screen ID", { Decoder = KITCHEN, State = "Off" }, "TOV SET DEC 002 OUTPUT OSD OFF" },
    { "Display Power", { Decoder = KITCHEN, State = "On" }, "TOV SET DEC 002 CEC SEND 40 04" },
    { "Display Power", { Decoder = KITCHEN, State = "Off" }, "TOV SET DEC 002 CEC SEND 40 36" },
    { "Set Relay", { Endpoint = KITCHEN, Relay = "1", State = "Closed" }, "TOV SET DEC 002 RELAY 1 CLOSE" },
    { "Set Relay", { Endpoint = APPLE_TV, Relay = "2", State = "Open" }, "TOV SET ENC 001 RELAY 2 OPEN" },
    { "Set IO Output", { Endpoint = CABLE, IO = "2", Level = "High" }, "TOV SET ENC 002 IO 2 OUT 1" },
    { "Set IO Output", { Endpoint = ROOM, IO = "1", Level = "Low" }, "TOV SET DEC 001 IO 1 OUT 0" },
    { "Identify Endpoint", { Endpoint = KITCHEN }, "TOV SET DEC 002 LED ON 90" },
    { "Identify Endpoint", { Endpoint = APPLE_TV }, "TOV SET ENC 001 LED ON 90" },
  }) do
    T.eq(case[3], sent(case[1], case[2]), { case[3] })
  end
  local routes = emu.decoders[1].routes
  T.eq("the routes are the ones asked for", { routes.ir, routes.serial, routes.cec }, { 2, 2, 2 })
  T.eq("each encoder has the EDID of its own decoder", { emu.encoders[1].edid, emu.encoders[2].edid }, {
    "CP002",
    "CP001",
  })
  T.eq("the audio input is back on HDMI", emu.encoders[2].audioInput, "HDMI")
  T.eq("and the output is unmuted", emu.decoders[2].mute, false)
end

T.section("Polled changes made elsewhere reach the proxy")
do
  -- A switch of the whole decoder shows in the status block's From column, and
  -- the decoder's detail block has the sources in effect.
  Local.resetRecords()
  emu:switch(1, 0, "VIDEO")
  emu:switch(1, 3, "ALL")
  Local.advance(11000)
  T.contains("a whole-decoder switch is reported at the next poll", ioc(), "1002>2000 V")
  T.eq("as the detail block has it", Local.source(1), "3")
  -- A signal pinned on its own changes only the detail block, which the driver
  -- reads for one endpoint a poll.
  Local.resetRecords()
  emu:switch(1, 2, "VIDEO")
  Local.advance(90 * 1000)
  T.contains("and a pinned one once its detail is read again", ioc(), "1001>2000 V")
end

T.section("A From column that reads 000 for a decoder with a source")
do
  -- From is the whole route, which a signal pinned on its own does not follow. A
  -- controller printed 000 there for a decoder whose detail block named an
  -- encoder for video and audio in both its >>Fix and its >>Sel row.
  emu:switch(2, 0, "ALL")
  emu:switch(2, 1, "VIDEO")
  emu:switch(2, 1, "AUDIO")
  Local.resetRecords()
  ExecuteCommand("LUA_ACTION", { ACTION = "Refresh_Status" })
  Local.advance(2000)
  T.eq("the video source is read from the detail block", Local.source(2), "1")
  local _, _, report = T.capture(function()
    ExecuteCommand("Print Endpoint Report", {})
  end)
  T.contains("as the audio source is", report:match("Decoder 2 [^\n]*"), "video from 1, audio from 1")
  emu:switch(2, 0, "VIDEO")
  ExecuteCommand("LUA_ACTION", { ACTION = "Refresh_Status" })
  Local.advance(2000)
  T.eq("unpinned, video follows the whole route", Local.source(2), "0")
  T.contains("and the proxy is told there is no video input", ioc(), "-1>2001 V")
end

T.section("A name that ends like the detail block's title")
do
  -- The block is headed "X4UH-CB Decoder Info", and a name is free text.
  emu:switch(4, 1, "AUDIO")
  ExecuteCommand("LUA_ACTION", { ACTION = "Refresh_Status" })
  Local.advance(2000)
  emu.decoders[4].name = "Lobby Info"
  emu.encoders[3].name = "Kiosk Info"
  emu:switch(4, 3, "AUDIO")
  ExecuteCommand("LUA_ACTION", { ACTION = "Refresh_Status" })
  Local.advance(2000)
  local _, _, report = T.capture(function()
    ExecuteCommand("Print Endpoint Report", {})
  end)
  T.contains("a decoder's is read", report, "Decoder 4 - Lobby Info")
  T.contains("an encoder's is read", report, "Encoder 3 - Kiosk Info")
  T.contains("with the rest of its detail", report:match("Lobby Info[^\n]*"), "audio from 3")
end

T.section("A route the driver makes stays through the polls after it")
do
  wholeRoute(1, 1)
  Local.resetRecords()
  setInput({ INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(90 * 1000)
  T.eq("the From column still names the whole route", emu.decoders[1].route, 1)
  T.eq("video stays where it was routed", Local.source(1), "2")
  T.excludes("and the polls do not report the whole route back", ioc(), "1000>2000")
end

--- Has the controller list a decoder on another encoder than its routes say, as one
--- did for 2 to 5 s from about 4.5 s after a route: in From, and in the >>Sel row for
--- video and audio. The pins stay right.
local function listOld(id, encoder)
  emu.decoders[id].route = encoder
  emu.decoders[id].routes.video = encoder
  emu.decoders[id].routes.audio = encoder
end

--- Has the driver read every decoder now.
local function refresh()
  ExecuteCommand("LUA_ACTION", { ACTION = "Refresh_Status" })
  Local.advance(1000)
end

T.section("The old source listed again after a selection")
do
  wholeRoute(1, 1)
  setInput({ INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(4000)
  Local.resetRecords()
  listOld(1, 1)
  refresh()
  T.eq("the proxy is not told of it", ioc(), "")
  T.eq("the source is the pinned one", Local.source(1), "2")
  Local.advance(60 * 1000)
  listOld(1, 3)
  refresh()
  T.eq("nor however late it is", ioc(), "")
  emu:switch(1, 3, "VIDEO")
  refresh()
  T.eq("a pin made elsewhere is told at once", ioc(), "1002>2000 V")
end

T.section("The old source listed again after All Signals and No Source")
do
  wholeRoute(1, 1)
  ExecuteCommand(
    "Route",
    { Decoder = "Decoder 1 - Living Room", Encoder = "Encoder 2 - Cable", Signal = "All Signals" }
  )
  Local.advance(4000)
  Local.resetRecords()
  listOld(1, 1)
  refresh()
  T.eq("the proxy is not told of it after All Signals", ioc(), "")
  listOld(1, 2)
  Local.advance(30 * 1000)
  T.eq("nor of the right one, which it has", ioc(), "")

  ExecuteCommand("Route", { Decoder = "Decoder 1 - Living Room", Encoder = "No Source", Signal = "Video and Audio" })
  Local.advance(4000)
  Local.resetRecords()
  listOld(1, 2)
  refresh()
  T.eq("nor after No Source", ioc(), "")
  T.eq("where there is no source", Local.source(1), "0")
  -- Still listed long after: not the old source, but a switch made elsewhere.
  Local.advance(30 * 1000)
  T.eq("a source that stays is told", ioc(), "1001>2000 V, 1001>2000 A")
end

T.section("A signal unpinned elsewhere right after a route")
do
  wholeRoute(1, 3)
  setInput({ INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(1000)
  Local.resetRecords()
  emu:switch(1, 0, "VIDEO")
  refresh()
  T.eq("is told at once", ioc(), "1002>2000 V")
end

T.section("No Source after the whole route moved to the pinned source")
do
  -- A controller did this some seconds after the pins were made, and left the
  -- signals with no pin where they were.
  wholeRoute(1, 1)
  setInput({ INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(1000)
  listOld(1, 2)
  Local.advance(30 * 1000)
  ExecuteCommand("Route", { Decoder = "Decoder 1 - Living Room", Encoder = "No Source", Signal = "Video and Audio" })
  Local.advance(1000)
  T.eq("the other signals stay on their own source", selected(1), { 0, 0, 1, 1, 1, 1 })

  setInput({ INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(1000)
  listOld(1, 2)
  ExecuteCommand("Route", { Decoder = "Decoder 1 - Living Room", Encoder = "No Source", Signal = "Video and Audio" })
  Local.advance(1000)
  T.eq("it is cleared though no poll has read it", emu.decoders[1].route, 0)
  T.eq("so video and audio have no source", selected(1), { 0, 0, 1, 1, 1, 1 })
end

T.section("A decoder in a video wall that still lists its pins")
do
  -- One did after it joined: the wall's source is in effect.
  emu.decoders[4].fixed.video, emu.decoders[4].fixed.audio = 2, 2
  listOld(4, 3)
  refresh()
  T.eq("is on the wall's source", Local.source(4), "3")
end

T.section("No Source on a decoder whose port is set up for serial pass-through")
do
  emu.decoders[1].guest.enabled = true
  wholeRoute(1, 3)
  local before = #emu.log
  log:setLogMode("Print")
  local _, _, output = T.capture(function()
    ExecuteCommand("Route", { Decoder = "Decoder 1 - Living Room", Encoder = "No Source", Signal = "Video" })
    Local.advance(1000)
  end)
  log:setLogMode("")
  T.excludes(
    "asks for no RS-232 route, which the controller refuses",
    table.concat(switchesSince(before), "|"),
    "RS232"
  )
  T.excludes("so none fails", output, "failed")
  emu.decoders[1].guest.enabled = false
  wholeRoute(1, 1)
end

T.section("No Source on a decoder with a whole route")
do
  wholeRoute(1, 3)
  local before = #emu.log
  Local.resetRecords()
  ExecuteCommand("Route", { Decoder = "Decoder 1 - Living Room", Encoder = "No Source", Signal = "Video" })
  Local.advance(1000)
  T.eq("video has no source, and every other signal stays", selected(1), { 0, 3, 3, 3, 3, 3 })
  T.eq("as the whole route is cleared", emu.decoders[1].route, 0)
  T.eq("the proxy is told", ioc(), "-1>2000 V")
  T.eq("pinning what stays before anything moves", switchesSince(before), {
    "TOV SET DEC 001 SWITCH 003 AUDIO",
    "TOV SET DEC 001 SWITCH 003 IR",
    "TOV SET DEC 001 SWITCH 003 RS232",
    "TOV SET DEC 001 SWITCH 003 USB",
    "TOV SET DEC 001 SWITCH 003 CEC",
    "TOV SET DEC 001 SWITCH 000 ALL",
    "TOV SET DEC 001 SWITCH 000 VIDEO",
  })
  before = #emu.log
  ExecuteCommand("Route", { Decoder = "Decoder 1 - Living Room", Encoder = "No Source", Signal = "Audio" })
  Local.advance(1000)
  T.eq("and the next clears it again, in case it has moved", switchesSince(before), {
    "TOV SET DEC 001 SWITCH 000 ALL",
    "TOV SET DEC 001 SWITCH 000 AUDIO",
  })
  T.eq("for audio too", selected(1), { 0, 0, 3, 3, 3, 3 })
end

T.section("No Source keeps signals as the detail block has them")
do
  -- Signals with no pin of their own that a controller showed at 000 under a
  -- whole route of 002: they are left at 000.
  wholeRoute(2, 2)
  emu.decoders[2].fixed = { video = 2, audio = 2, ir = 0, serial = 0, usb = 2, cec = 0 }
  emu.decoders[2].routes = { video = 2, audio = 2, ir = 0, serial = 0, usb = 2, cec = 0 }
  ExecuteCommand("LUA_ACTION", { ACTION = "Refresh_Status" })
  Local.advance(2000)
  local before = #emu.log
  ExecuteCommand("Route", { Decoder = "Decoder 2 - Kitchen", Encoder = "No Source", Signal = "Video" })
  Local.advance(1000)
  T.eq("only the whole route is cleared, and video unpinned", switchesSince(before), {
    "TOV SET DEC 002 SWITCH 000 ALL",
    "TOV SET DEC 002 SWITCH 000 VIDEO",
  })
  T.eq("so nothing else moves", selected(2), { 0, 2, 0, 0, 2, 0 })
end

T.section("Room off: Disconnect Source on a decoder with a whole route")
do
  wholeRoute(1, 3)
  Properties["USB Follows Video"] = "Yes"
  Properties["Room Off Action"] = "Disconnect Source"
  Local.advance(3000)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2000", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("video, audio and the USB that follows video go; the rest stay", selected(1), { 0, 0, 3, 3, 0, 3 })
  T.eq("with no whole route", emu.decoders[1].route, 0)
  setInput({ INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(1000)
  T.eq("the next selection routes them again", selected(1), { 2, 2, 3, 3, 2, 3 })
  Properties["USB Follows Video"] = "No"
  Properties["Room Off Action"] = "Turn Off Decoder Output"
end

T.section("All Signals routes the whole decoder")
do
  wholeRoute(1, 1)
  emu:switch(1, 2, "VIDEO")
  ExecuteCommand("Route", { Decoder = "Decoder 1 - Living Room", Encoder = "Encoder 3 - TX3", Signal = "All Signals" })
  Local.advance(1000)
  T.eq("every signal comes from it", selected(1), { 3, 3, 3, 3, 3, 3 })
  T.eq("on the whole route", emu.decoders[1].route, 3)
  T.eq("with no pin left", emu.decoders[1].fixed, { video = 0, audio = 0, ir = 0, serial = 0, usb = 0, cec = 0 })
  ExecuteCommand("Route", { Decoder = "Decoder 1 - Living Room", Encoder = "No Source", Signal = "All Signals" })
  Local.advance(1000)
  T.eq("and from No Source, none does", selected(1), { 0, 0, 0, 0, 0, 0 })
end

T.section("A selection after a driver reload turns the output back on")
do
  Properties["Room Off Action"] = "Turn Off Decoder Output"
  Local.advance(3000)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("room off turned the output off", emu.decoders[2].output, false)
  -- A reload is a fresh Lua state over the same persistent storage; it has to
  -- learn from the controller that the output is off.
  OnDriverDestroyed()
  Local.clearTimers()
  T.unload("^lib%.", "^tovi%.", "^constants$")
  ShimUpdateDriver()
  h.net.restore()
  -- The room selects before the driver has even connected, let alone read
  -- that decoder's detail.
  h = Fixtures.boot({ emu = emu, connect = false })
  Local.advance(200)
  setInput({ INPUT = "1001", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(2000)
  T.eq("the selection is made", emu.decoders[2].routes.video, 2)
  T.eq("and the screen is not left dark", emu.decoders[2].output, true)
end

T.section("No Source before the routes have been read only unpins")
do
  -- Until the decoder's detail has been read, what its whole route carries is
  -- not known, so it is not cleared.
  wholeRoute(1, 3)
  OnDriverDestroyed()
  Local.clearTimers()
  T.unload("^lib%.", "^tovi%.", "^constants$")
  ShimUpdateDriver()
  h.net.restore()
  h = Fixtures.boot({ emu = emu, connect = false })
  Local.advance(200)
  local before = #emu.log
  ExecuteCommand("Route", { Decoder = "Decoder 1 - Living Room", Encoder = "No Source", Signal = "Video" })
  Local.advance(2000)
  T.eq("so the whole route is left alone", switchesSince(before), { "TOV SET DEC 001 SWITCH 000 VIDEO" })
  T.eq("and every signal stays on it", selected(1), { 3, 3, 3, 3, 3, 3 })
  T.eq("which the proxy is told", Local.source(1), "3")
end

T.section("A selection after Reset Driver turns the output back on")
do
  Properties["Room Off Action"] = "Turn Off Decoder Output"
  Local.advance(3000)
  ReceivedFromProxy(5001, "DISCONNECT_OUTPUT", { OUTPUT = "2001", VIDEO = "True", AUDIO = "True", CLASS = "HDMI" })
  Local.advance(3000)
  T.eq("room off turned the output off", emu.decoders[2].output, false)
  ExecuteCommand("Reset Driver", { ["Are You Sure?"] = "Yes" })
  Local.advance(300)
  -- The room selects before the reset driver has rediscovered that decoder.
  setInput({ INPUT = "1001", OUTPUT = "2001", VIDEO = "True", AUDIO = "False", CLASS = "HDMI" })
  Local.advance(2000)
  T.eq("the selection is made", emu.decoders[2].routes.video, 2)
  T.eq("and the screen is not left dark", emu.decoders[2].output, true)
end

T.finish()
