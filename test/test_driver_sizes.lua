-- Pins how a driver size (variants.json) bounds the AV switch side only:
--   * the driver reads its encoder inputs and decoder outputs from its own
--     capabilities, so routes beyond them are never reported to the proxy, where
--     those connections do not exist;
--   * an encoder routed to a decoder inside the size is reported, and one beyond
--     the size reads as no input;
--   * endpoints beyond the size are still discovered, monitored, given IR and
--     RS-232 connections, and listed in the programming conditionals;
--   * instances of different sizes elect one update leader between them and keep
--     their update settings in step;
--   * the Update Drivers action updates every size from its Update Channel, even
--     one that is up to date.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_sizes.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local

package.loaded["lib.driver-filenames"] = { "orei_tovi_4x4.c4z", "orei_tovi_8x8.c4z" } -- what the build writes in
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
  Local.advance(3000)
  T.eq("listed for programming beyond the size", Fixtures.listItems("Event endpoint"), {
    "Encoder 1 - TX1",
    "Encoder 2 - TX2",
    "Encoder 5 - TX5",
    "Encoder 6 - TX6",
    "Decoder 1 - RX1",
    "Decoder 2 - RX2",
    "Decoder 6 - RX6",
  })
  T.eq("and monitored", Fixtures.test("Endpoint is online", "Decoder 6 - RX6"), true)
  Fixtures.clearFires()
  emu:setOnline("DEC", 6, false)
  Local.advance(20 * 1000)
  T.eq("with its own events", Fixtures.firesOf("Endpoint Offline"), { "Decoder 6" })
  emu:setOnline("DEC", 6, true)
  Local.advance(10 * 1000)
  T.eq("both ways", Fixtures.firesOf("Endpoint Online"), { "Decoder 6" })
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
  T.contains("and known to the driver", Fixtures.reportLine("Decoder 6"), "video from 5")
  T.eq("but not reported to the proxy", ioc(), "")
end

T.section("Update Drivers")
do
  local updater = require("lib.github-updater")
  local asked = {}
  updater.updateAll = function(_, repo, filenames, prerelease, force)
    asked[#asked + 1] = { repo, filenames, prerelease, force }
    return require("deferred").new():resolve({})
  end
  local FILES = { "orei_tovi_4x4.c4z", "orei_tovi_8x8.c4z" }
  Properties["Update Channel"] = "Production"
  ExecuteCommand("LUA_ACTION", { ACTION = "Update_Drivers" })
  T.eq("every size, forced", asked, { { "finitelabs/control4-orei-tovi", FILES, false, true } })
  Properties["Update Channel"] = "Prerelease"
  ExecuteCommand("LUA_ACTION", { ACTION = "Update_Drivers" })
  T.eq("from the channel that is set", asked[2], { "finitelabs/control4-orei-tovi", FILES, true, true })
  Properties["Update Channel"] = "Production"
  updater.updateAll = nil
end

T.section("One update leader across every installed size")
do
  local myId = C4:GetDeviceID()
  local installed = { ["orei_tovi_4x4.c4z"] = { [myId] = {} }, ["orei_tovi_8x8.c4z"] = { [myId - 1] = {} } }
  C4.GetDriverFileName = function()
    return "orei_tovi_4x4.c4z"
  end
  C4.GetDevicesByC4iName = function(_, filename)
    return installed[filename]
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
  T.eq("settings reach the 8x8", sent, { string.format("%d SET_UPDATE_SETTING Update Channel=Prerelease", myId - 1) })

  sent = {}
  ExecuteCommand("SET_UPDATE_SETTING", { Name = "Automatic Updates", Value = "Off" })
  T.eq("and a setting from the 8x8 is taken", Properties["Automatic Updates"], "Off")
  T.eq("without sending it back", sent, {})
  Properties["Automatic Updates"] = "True"

  installed["orei_tovi_8x8.c4z"] = { [myId + 1] = {} }
  Local.advance(30 * 60 * 1000)
  T.eq("the lowest id leads whatever its size", checks, 1)
end

T.finish()
