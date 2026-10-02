-- Pins the controller connection: configuration states, reconnect with backoff,
-- an unresponsive controller, Telnet echo and banner variations, serial control
-- through the controller's rear RS-232 port, and the operator actions.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_connection.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local

T.section("Not configured")
local h = Fixtures.boot({ properties = { ["IP Address"] = "" }, connect = false })
do
  Local.advance(1000)
  T.eq("asks for the address", Properties["Driver Status"], "Enter the controller's IP address")
  T.eq("no socket opened", #h.net.clients, 0)
  T.eq("controller offline variable", Variables["Controller Online"], "0")
end

T.section("Refused, then reachable")
do
  h.net.refuse = true
  Properties["IP Address"] = " 192.168.6.100 "
  OnPropertyChanged("IP Address")
  Local.advance(100)
  T.contains("reports the failure", Properties["Driver Status"], "Disconnected: Connection refused")
  local attempts = #h.net.clients
  Local.advance(1000)
  T.eq("waits before retrying", #h.net.clients, attempts)
  h.net.refuse = false
  Local.advance(10 * 1000)
  T.eq("connected", Properties["Driver Status"], "Connected")
  T.eq("address trimmed", h.net.current().host, "192.168.6.100")
  T.eq("telnet port", h.net.current().port, 23)
  T.truthy("connected event", Local.fired("Controller Connected"))
  T.eq("conditional", TC.CONTROLLER_CONNECTED("CONTROLLER_CONNECTED", { VALUE = "Connected" }), true)
end

T.section("Controller drops the connection")
do
  Local.resetRecords()
  h.net.current():drop()
  Local.advance(10)
  T.truthy("disconnected event", Local.fired("Controller Disconnected"))
  T.eq("variable", Variables["Controller Online"], "0")
  T.contains("status", Properties["Driver Status"], "retrying")
  Local.advance(5000)
  T.eq("reconnected", Properties["Driver Status"], "Connected")
  T.eq("variable back", Variables["Controller Online"], "1")
end

T.section("Unresponsive controller")
do
  Local.resetRecords()
  -- Accepts the socket but never answers, not even with a banner prompt.
  h.emu.unresponsive = true
  h.emu.banner = false
  Local.advance(2 * 60 * 1000)
  T.truthy("gave up on the session", Local.fired("Controller Disconnected"))
  local status = Properties["Driver Status"]
  T.check("keeps the reason visible", status:find("No prompt from the controller", 1, true) ~= nil, status)
  T.check("and keeps trying", status:find("retrying", 1, true) or status:find("Reconnecting", 1, true), status)
  h.emu.unresponsive = false
  h.emu.banner = true
  Local.advance(2 * 60 * 1000)
  T.eq("recovered", Properties["Driver Status"], "Connected")
end

T.section("Echoing server without a banner")
do
  h.emu.echo = true
  h.emu.banner = false
  ExecuteCommand("LUA_ACTION", { ACTION = "Reconnect" })
  Local.advance(3000)
  T.eq("connected", Properties["Driver Status"], "Connected")
  h.emu.decoders[1].routes.video = 2
  Local.advance(11 * 1000)
  T.eq("still parses status with echo", Variables["Decoder 1 Source"], "2")
  h.emu.echo = false
  h.emu.banner = true
end

T.section("Changing the address reconnects")
do
  Properties["IP Address"] = "192.168.6.101"
  OnPropertyChanged("IP Address")
  Local.advance(2000)
  T.eq("new host", h.net.current().host, "192.168.6.101")
  T.eq("connected", Properties["Driver Status"], "Connected")
  Properties["Port"] = "8000"
  OnPropertyChanged("Port")
  Local.advance(2000)
  T.eq("new port", h.net.current().port, 8000)
end

T.section("Raw commands")
do
  local before = #h.emu.log
  ExecuteCommand("Send Raw Command", { Command = "TOV SET RESET ALL" })
  ExecuteCommand("Send Raw Command", { Command = "TOV SET NETWORK TELNET OFF" })
  Local.advance(500)
  T.eq("dangerous commands refused", #h.emu.log, before)
  local ok, _, output = T.capture(function()
    ExecuteCommand("Send Raw Command", { Command = "TOV GET DEC 001 STATUS" })
    Local.advance(500)
  end)
  T.truthy("ran", ok)
  T.contains("printed the reply", output, "X4UH-CB Decoder Info")
end

T.section("Serial control method")
do
  -- The controller's rear RS-232 port behind a Control4 serial port.
  local conn = {}
  local inbound = ""
  function C4:SendToSerial(idBinding, data)
    table.insert(Local.serial, { binding = idBinding, data = data })
    inbound = inbound .. data
    while true do
      local line, rest = inbound:match("^(.-)\r(.*)$")
      if not line then
        break
      end
      inbound = rest
      local response = h.emu:handle(line, conn)
      if response ~= nil then
        C4:SetTimer(5, function()
          ReceivedFromSerial(1, (response ~= "" and (response .. "\r\n") or "") .. "X4UH-CB> ")
        end)
      end
    end
  end
  Properties["Control Method"] = "Serial"
  OnPropertyChanged("Control Method")
  Local.advance(1000)
  T.eq("waits for the binding", Properties["Driver Status"], "Bind the Controller RS-232 connection to a serial port")
  T.eq("address hidden", Local.attribs["IP Address"], 1)
  C4:Bind(800, 1, C4:GetDeviceID(), 1, "RS_232")
  OnBindingChanged(1, "RS_232", true, 800, 1)
  Local.advance(3000)
  T.eq("connected over serial", Properties["Driver Status"], "Connected")
  T.contains("left any stale guest mode first", Local.serial[1].data, "EXITGUEST")
  h.emu.decoders[2].routes.video = 1
  Local.advance(11 * 1000)
  T.eq("polls over serial", Variables["Decoder 2 Source"], "1")
  C4:Unbind(C4:GetDeviceID(), 1)
  OnBindingChanged(1, "RS_232", false, 800, 1)
  Local.advance(1000)
  T.eq("unbound", Properties["Driver Status"], "Bind the Controller RS-232 connection to a serial port")
  Properties["Control Method"] = "Network"
  OnPropertyChanged("Control Method")
  Local.advance(3000)
  T.eq("back on the network", Properties["Driver Status"], "Connected")
  T.eq("address shown", Local.attribs["IP Address"], 0)
end

T.section("Endpoint report")
do
  local ok, _, output = T.capture(function()
    ExecuteCommand("Print Endpoint Report", {})
  end)
  T.truthy("ran", ok)
  T.contains("lists decoders", output, "Decoder 1 - RX1")
  T.contains("with routes", output, "video from")
end

T.section("Reset Driver")
do
  ExecuteCommand("LUA_ACTION", { ACTION = "Reset_Driver", ["Are You Sure?"] = "No" })
  T.truthy("needs confirmation", Fixtures.bindingId("Decoder 1 IR"))
  ExecuteCommand("LUA_ACTION", { ACTION = "Reset_Driver", ["Are You Sure?"] = "Yes" })
  T.falsy("bindings removed", Fixtures.bindingId("Decoder 1 IR"))
  T.eq("variables removed", Variables["Decoder 1 Online"], nil)
  Local.advance(3000)
  T.eq("reconnected", Properties["Driver Status"], "Connected")
  T.truthy("rediscovered", Fixtures.bindingId("Decoder 1 IR"))
end

T.finish()
