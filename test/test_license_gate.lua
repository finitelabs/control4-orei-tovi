-- The DriverCentral build's license gate against the ToVi emulator, driven by the real vendored cloud client and a
-- fake Cloud driver (test/dc_cloud.lua): a build with no product stops at its load, and a licensed one routes, stops
-- once its license lapses and reconnects when licensed again.
--
-- Run from the driver root:
--   make test
-- or:
--   ./test/run_test.sh test_license_gate.lua

local T = require("testlib")

require("c4_shim")

-- A DriverCentral build made before its product exists (dc_pid 0) stops itself at its load: the cloud client stays
-- out, and the driver opens no connection to the controller, whatever it is configured with.
do
  local Fixtures = require("tovi_fixtures")
  local Local = Fixtures.Local
  require("dc_cloud")

  local emu, net = Fixtures.bootDriverCentral({ AC = 1, AS = "License Activated" }, 0)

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
  Fixtures.remove({ net = net })
end

-- The DriverCentral build's license gate against the ToVi emulator, driven by the real vendored cloud client and a
-- fake Cloud driver (test/dc_cloud.lua). A licensed driver routes and polls; once the license has read 0 for 30 reads
-- (five minutes) it disconnects and sends the controller nothing, with no connection event, and a license reconnects
-- it at once.
do
  local Fixtures = require("tovi_fixtures")
  local Local = Fixtures.Local
  local cloud = require("dc_cloud")

  local emu, net = Fixtures.bootDriverCentral({ AC = 1, AS = "License Activated" }, 999)

  --- `n` rounds of 10 s: one ping, then 10 s of clock (the gate's read, polls and the session's timers).
  local function round(n)
    for _ = 1, n or 1 do
      cloud.poll(1)
      Local.advance(10000)
    end
  end

  --- How many lines the controller hears while `fn` runs and two more seconds pass.
  local function heard(fn)
    local before = #emu.log
    fn()
    Local.advance(2000)
    return #emu.log - before
  end

  local function route()
    ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", AUDIO = "True", VIDEO = "True" })
  end

  T.section("A licensed driver routes and polls")
  do
    T.eq("connected", Properties["Driver Status"], "Connected")
    T.eq("a route reaches the controller", heard(route) > 0, true)
    round(40)
    T.eq("still connected 400 s later", Properties["Driver Status"], "Connected")
  end

  T.section("A lapsed license disconnects it after 30 reads, and the controller hears nothing while stopped")
  do
    Local.resetRecords()
    cloud.answer = { AC = 0, AS = "Invalid License" }
    round(29)
    T.eq("29 reads of 0: still connected", Properties["Driver Status"], "Connected")
    round()
    T.eq("the 30th read stops it", Properties["Driver Status"], "No active license")
    T.eq("its connection is closed", net.clients[#net.clients].open, false)
    T.eq(
      "no connection event fires for a controller that has not gone anywhere",
      Local.fired("Controller Disconnected"),
      false
    )
    local clients = #net.clients
    local lines = heard(function()
      route()
      ExecuteCommand("Refresh Status", {})
      Properties["IP Address"] = "192.168.6.101"
      OnPropertyChanged("IP Address")
      ExecuteCommand("Reconnect", {})
      round(6)
    end)
    T.eq("a route, a refresh, a reconnect and a minute of polls send nothing", lines, 0)
    T.eq("and open no connection", #net.clients, clients)
    T.eq("Driver Status still says why", Properties["Driver Status"], "No active license")
    T.eq("Controller Online reads false", Variables["Controller Online"], "0")
    T.eq("as the conditional does", Fixtures.test("CONTROLLER_CONNECTED", "Connected"), false)
  end

  T.section("A license reconnects it at once")
  do
    Properties["IP Address"] = "192.168.6.100"
    cloud.answer = { AC = 1, AS = "License Activated" }
    Local.resetRecords()
    cloud.say({ AC = 1, AS = "License Activated" })
    Local.advance(2000)
    T.eq("connected without waiting for a read", Properties["Driver Status"], "Connected")
    T.eq("no disconnect event for a controller that never went anywhere", Local.fired("Controller Disconnected"), false)
    T.eq("nor a connect event", Local.fired("Controller Connected"), false)
    T.eq("Controller Online reads true", Variables["Controller Online"], "1")
    T.eq("and a route reaches the controller again", heard(route) > 0, true)
  end

  T.section("Once it has reconnected, a Reconnect fires connection events again")
  do
    Local.resetRecords()
    ExecuteCommand("Reconnect", {})
    T.eq("Controller Online reads false while it reconnects", Variables["Controller Online"], "0")
    T.eq("Controller Disconnected fires", Local.fired("Controller Disconnected"), true)
    Local.advance(2000)
    T.eq("connected again", Properties["Driver Status"], "Connected")
    T.eq("and Controller Connected fires", Local.fired("Controller Connected"), true)
  end

  T.section("Reset Driver while a lapsed license has it stopped")
  do
    cloud.answer = { AC = 0, AS = "Invalid License" }
    round(30)
    local clients = #net.clients
    ExecuteCommand("Reset Driver", { ["Are You Sure?"] = "Yes" })
    round(3)
    T.eq("leaves Driver Status saying why", Properties["Driver Status"], "No active license")
    T.eq("and opens no connection", #net.clients, clients)
    Properties["IP Address"] = "192.168.6.100"
    cloud.answer = { AC = 1, AS = "License Activated" }
    Local.resetRecords()
    cloud.say({ AC = 1, AS = "License Activated" })
    Local.advance(2000)
    T.eq("a license then connects it, as on a fresh install", Local.fired("Controller Connected"), true)
  end
end

T.finish()
