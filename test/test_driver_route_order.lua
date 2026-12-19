-- Pins what happens when routes are asked for close together, against the in-process
-- ToVi emulator:
--   * a route made before the last one was answered builds on it: No Source keeps what
--     an earlier command in the same programming routed, and a preset saved right after
--     a route holds that route;
--   * a job that works through many decoders (Recall Routing Preset, No Source for every
--     decoder) leaves a signal alone that something newer has routed meanwhile, and only
--     that signal;
--   * it goes on past a decoder that is offline or a command that gets no answer, and
--     says so when the connection is lost;
--   * a route whose answer was lost is read back.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_route_order.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local
local log = require("lib.logging")

local h = Fixtures.boot({
  emulator = {
    encoders = { [1] = {}, [2] = {}, [3] = {} },
    decoders = { [1] = {}, [2] = {}, [3] = {}, [4] = {} },
  },
})
local emu = h.emu
local SIGNALS = { "VIDEO", "AUDIO", "IR", "RS232", "USB", "CEC" }

local function route(decoder, encoder, signal)
  ExecuteCommand("Route", {
    Decoder = decoder == 0 and "All Decoders" or string.format("Decoder %d - RX%d", decoder, decoder),
    Encoder = encoder == 0 and "No Source" or string.format("Encoder %d - TX%d", encoder, encoder),
    Signal = signal or "Video and Audio",
  })
end

--- Puts every decoder on one encoder with no pins, and has the driver read it.
local function start(encoder)
  for id = 1, 4 do
    for _, signal in ipairs(SIGNALS) do
      emu:switch(id, 0, signal)
    end
    emu:switch(id, encoder, "ALL")
  end
  -- For some seconds after a route of its own the driver keeps the sources it knows.
  Local.advance(16000)
  ExecuteCommand("LUA_ACTION", { ACTION = "Refresh_Status" })
  Local.advance(5000)
end

--- A decoder's sources, in the order of its >>Sel row.
local function selected(id)
  local r = emu.decoders[id].routes
  return { r.video, r.audio, r.ir, r.serial, r.usb, r.cec }
end

--- Each decoder's video and audio source.
local function pictures()
  local list = {}
  for id = 1, 4 do
    list[id] = emu.decoders[id].routes.video .. "/" .. emu.decoders[id].routes.audio
  end
  return table.concat(list, " ")
end

--- Runs fn with logging on and returns what it printed.
local function logged(fn)
  log:setLogMode("Print")
  local ok, err, output = T.capture(fn)
  log:setLogMode("")
  if not ok then
    error(err, 0)
  end
  return output
end

--- Has the controller run the next such command and never answer it.
--- @return fun(): boolean lost Whether it has.
local function loseAnswerTo(command)
  local handle, lost = emu.handle, false
  emu.handle = function(self, line, conn)
    local answer = handle(self, line, conn)
    if line == command then
      emu.handle, lost = handle, true
      return nil
    end
    return answer
  end
  return function()
    return lost
  end
end

T.section("Two routes in one programming event")
do
  start(1)
  route(1, 2, "Audio")
  route(1, 0, "Video")
  Local.advance(2000)
  T.eq("audio routed first stays where No Source for video finds it", selected(1), { 0, 2, 1, 1, 1, 1 })

  start(1)
  route(1, 2, "All Signals")
  route(1, 0, "Video")
  Local.advance(2000)
  T.eq("so does every signal", selected(1), { 0, 2, 2, 2, 2, 2 })

  start(1)
  route(1, 0, "Video")
  route(1, 0, "Audio")
  Local.advance(2000)
  T.eq("No Source twice leaves neither", selected(1), { 0, 0, 1, 1, 1, 1 })

  start(1)
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "-1", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "-1", OUTPUT = "2000", VIDEO = "False", AUDIO = "True" })
  Local.advance(2000)
  T.eq("nor does a room that drops one leg after the other", pictures(), "0/0 1/1 1/1 1/1")
end

T.section("A preset saved right after a route")
do
  start(1)
  route(2, 3)
  ExecuteCommand("Save Routing Preset", { Preset = "1" })
  Local.advance(1000)
  route(0, 2)
  Local.advance(1000)
  T.eq("everything moved", pictures(), "2/2 2/2 2/2 2/2")
  ExecuteCommand("Recall Routing Preset", { Preset = "1" })
  Local.advance(3000)
  T.eq("holds that route", pictures(), "1/1 3/3 1/1 1/1")
end

T.section("Something newer than a job over many decoders")
do
  start(1)
  ExecuteCommand("Save Routing Preset", { Preset = "2" })
  route(0, 2)
  Local.advance(1000)

  ExecuteCommand("Recall Routing Preset", { Preset = "2" })
  route(4, 3)
  Local.advance(3000)
  T.eq("a route made during a recall stands", pictures(), "1/1 1/1 1/1 3/3")

  route(0, 2)
  Local.advance(1000)
  ExecuteCommand("Recall Routing Preset", { Preset = "2" })
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1002", OUTPUT = "2003", VIDEO = "True", AUDIO = "True" })
  Local.advance(3000)
  T.eq("so does a room's selection", pictures(), "1/1 1/1 1/1 3/3")

  route(0, 2)
  Local.advance(1000)
  ExecuteCommand("Recall Routing Preset", { Preset = "2" })
  route(4, 3, "Audio")
  Local.advance(3000)
  T.eq("an audio route leaves the recalled video", pictures(), "1/1 1/1 1/1 1/3")

  route(0, 2)
  Local.advance(1000)
  route(0, 0)
  route(0, 3)
  Local.advance(5000)
  T.eq("every decoder routed after No Source", pictures(), "3/3 3/3 3/3 3/3")

  route(0, 0)
  ExecuteCommand("Recall Routing Preset", { Preset = "2" })
  Local.advance(5000)
  T.eq("or recalled after it", pictures(), "1/1 1/1 1/1 1/1")
end

T.section("A job goes on past a decoder that fails")
do
  start(1)
  ExecuteCommand("Save Routing Preset", { Preset = "3" })
  route(0, 2)
  Local.advance(1000)
  emu:setOnline("DEC", 2, false)
  ExecuteCommand("Recall Routing Preset", { Preset = "3" })
  Local.advance(3000)
  T.eq("an offline one", pictures(), "1/1 2/2 1/1 1/1")
  route(0, 0)
  Local.advance(5000)
  T.eq("and No Source too", pictures(), "0/0 2/2 0/0 0/0")
  emu:setOnline("DEC", 2, true)
  Local.advance(30000)

  start(2)
  local lost = loseAnswerTo("TOV SET DEC 002 SWITCH 001 AUDIO")
  ExecuteCommand("Recall Routing Preset", { Preset = "3" })
  Local.advance(60000)
  T.truthy("an answer was lost", lost())
  T.eq("one whose last command got no answer", pictures(), "1/1 1/1 1/1 1/1")

  start(2)
  local output = logged(function()
    ExecuteCommand("Recall Routing Preset", { Preset = "3" })
    -- Decoder 3 of 4 is being routed by then.
    Local.advance(20)
    h.net.current():drop()
    Local.advance(1000)
  end)
  T.contains(
    "but stops with the connection, and says so",
    output,
    "Routing stopped: the connection was lost with 1 decoder(s) to go"
  )
  Local.advance(30000)
end

T.section("A route whose answer was lost")
do
  start(1)
  local lost = loseAnswerTo("TOV SET DEC 003 SWITCH 002 VIDEO")
  route(3, 2, "Video")
  Local.advance(30000)
  T.eq("was made", { lost(), emu.decoders[3].routes.video }, { true, 2 })
  T.contains("and is read back", Fixtures.reportLine("Decoder 3"), "video from 2")
end

T.finish()
