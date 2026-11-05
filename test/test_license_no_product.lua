-- A DriverCentral build made before its product exists (dc_pid 0) stops itself at its load: the cloud client stays
-- out, and the driver opens no connection to the controller, whatever it is configured with.
--
-- Run from the driver root:
--   make test
-- or:
--   ./test/run_test.sh test_license_no_product.lua

require("c4_shim")
local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local
require("dc_cloud")
local common = dofile((debug.getinfo(1, "S").source:match("@(.*[/\\])") or "./") .. "license_gate_common.lua")

local emu, net = common.boot({ AC = 1, AS = "License Activated" }, 0)

T.section("With no product, the driver is stopped from its load")
do
  T.eq("the cloud client is not loaded", package.loaded["cloud-client-byte"], nil)
  T.eq("Driver Status", Properties["Driver Status"], "No active license")
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", AUDIO = "True", VIDEO = "True" })
  ExecuteCommand("Refresh Status", {})
  ExecuteCommand("Reconnect", {})
  Local.advance(120000)
  T.eq("no connection opens", #net.clients, 0)
  T.eq("and the controller hears nothing", #emu.log, 0)
end

T.finish()
