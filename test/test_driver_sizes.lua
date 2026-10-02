-- Pins how a driver size (variants.json) bounds the AV switch side only:
--   * the driver reads its encoder inputs and decoder outputs from its own
--     capabilities, so routes beyond them are never reported to the proxy, where
--     those connections do not exist;
--   * an encoder routed to a decoder inside the size is reported, and one beyond
--     the size reads as no input;
--   * endpoints beyond the size are still discovered, monitored, and given IR and
--     RS-232 connections and programming.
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

T.finish()
