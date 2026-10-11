-- Pins how a driver size (variants.json) bounds the AV switch side only:
--   * the driver reads its encoder inputs and decoder outputs from its own
--     capabilities, so routes beyond them are never reported to the proxy, where
--     those connections do not exist;
--   * an encoder routed to a decoder inside the size is reported, and one beyond
--     the size reads as no input;
--   * endpoints beyond the size are still discovered, monitored, and given IR and
--     RS-232 connections and programming;
--   * instances of different sizes elect one update leader between them and keep
--     their update settings in step.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_sizes.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local

local h = Fixtures.boot({
  avSize = { encoders = 4, decoders = 4 },
  emulator = {
    encoders = { [1] = {}, [2] = {}, [5] = {}, [6] = {} },
    decoders = { [1] = { source = 1 }, [2] = { source = 5 }, [6] = { source = 2 } },
  },
})
local emu = h.emu

--- INPUT_OUTPUT_CHANGED notifications as "input>output leg".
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

T.section("Every endpoint is discovered")
do
  T.eq("summary", Properties["Endpoints"], "4 encoders, 3 decoders")
  T.truthy("IR beyond the size", Fixtures.bindingId("Decoder 6 IR"))
  T.truthy("serial beyond the size", Fixtures.bindingId("Encoder 6 RS-232"))
  T.eq("variables beyond the size", Variables["Decoder 6 Online"], "1")
end

T.section("Only routes inside the size reach the proxy")
do
  local reported = ioc()
  T.contains("decoder 1 from encoder 1", reported, "1000>2000 V")
  T.contains("an encoder beyond the size reads as no input", reported, "-1>2001 V")
  T.excludes("nothing for a decoder beyond the size", reported, ">2005")
end

T.section("Selections inside the size still route")
do
  Local.resetRecords()
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  Local.advance(500)
  T.eq("routed", emu.decoders[1].routes.video, 2)
  T.contains("reported", ioc(), "1001>2000 V")
end

T.section("Programming can still route beyond the size")
do
  Local.resetRecords()
  ExecuteCommand("Route", { Decoder = "Decoder 6 - RX6", Encoder = "Encoder 5 - TX5", Signal = "Video" })
  Local.advance(500)
  T.eq("routed", emu.decoders[6].routes.video, 5)
  T.eq("source variable", Variables["Decoder 6 Source"], "5")
  T.eq("but not reported to the proxy", ioc(), "")
end

T.section("One update leader across every installed size")
do
  local myId = C4:GetDeviceID()
  DRIVER_FILENAMES = { "orei_tovi_4x4.c4z", "orei_tovi_8x8.c4z" }
  local installed = { ["orei_tovi_4x4.c4z"] = { [myId] = {} }, ["orei_tovi_8x8.c4z"] = { [myId - 1] = {} } }
  C4.GetDriverFileName = function()
    return "orei_tovi_4x4.c4z"
  end
  C4.GetDevicesByC4iName = function(_, filename)
    return installed[filename]
  end
  C4.SendUIRequest = function()
    return ""
  end
  local sent = {}
  C4.SendToDevice = function(_, deviceId, command, params)
    sent[#sent + 1] = string.format("%d %s %s=%s", deviceId, command, params.Name, params.Value)
  end
  local checks = 0
  UpdateDrivers = function()
    checks = checks + 1
  end
  Properties["Automatic Updates"] = "True"

  Local.advance(30 * 60 * 1000)
  T.eq("an 8x8 with a lower id leads", checks, 0)
  Properties["Update Channel"] = "Prerelease"
  OnPropertyChanged("Update Channel")
  T.eq("settings reach the 8x8", sent, { string.format("%d UPDATE_PROPERTY Update Channel=Prerelease", myId - 1) })

  installed["orei_tovi_8x8.c4z"] = { [myId + 1] = {} }
  Local.advance(30 * 60 * 1000)
  T.eq("the lowest id leads whatever its size", checks, 1)
end

T.finish()
