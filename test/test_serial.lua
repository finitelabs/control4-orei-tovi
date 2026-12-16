-- Pins the serial port's held writes: what a bound driver sends while new
-- settings are on their way waits until the endpoint takes guest mode again
-- after the newest of them, whichever answer comes first.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_serial.lua)

local T = require("testlib")
local Local = require("c4_local")
local deferred = require("deferred")
local SerialPort = require("tovi.serial")

local NINE_SIX = { baud = 9600, dataBits = 8, parity = "n", stopBits = 1 }

--- A decoder port whose settings requests the test answers, and whose guest-mode
--- writes it records.
local function newPort()
  local port = { requests = {}, exchanges = {} }
  port.serial = SerialPort:new({
    name = "Decoder 1 RS-232",
    kind = "DEC",
    id = 1,
    request = function(command)
      local d = deferred.new()
      port.requests[#port.requests + 1] = { command = command, answer = d }
      return d
    end,
    exchange = function(bytes)
      port.exchanges[#port.exchanges + 1] = bytes
      return deferred.new()
    end,
    deliver = function() end,
    twoWay = function()
      return true
    end,
    replyWaitMs = function()
      return 1000
    end,
  })
  return port
end

T.section("Two settings requests at once: the writes wait for the second")
do
  local port = newPort()
  port.serial:applySettings(NINE_SIX)
  port.serial:applySettings(NINE_SIX)
  port.serial:send("PWR?\r")
  T.eq("both requests are asked", { port.requests[1].command, port.requests[2].command }, {
    "TOV SET DEC 001 GUEST ON BR 5 BIT 8n1",
    "TOV SET DEC 001 GUEST ON BR 5 BIT 8n1",
  })
  port.requests[1].answer:resolve({})
  Local.advance(2000)
  T.eq("the first answer sends nothing", #port.exchanges, 0)
  port.requests[2].answer:resolve({})
  Local.advance(1400)
  T.eq("nor does the second, while the endpoint restarts its listener", #port.exchanges, 0)
  Local.advance(200)
  T.eq("then the write goes out in guest mode", port.exchanges, { "PWR?\r" })
end

T.section("An older request that fails does not send the writes either")
do
  local port = newPort()
  port.serial:applySettings(NINE_SIX)
  port.serial:applySettings(NINE_SIX)
  port.serial:send("PWR?\r")
  port.requests[1].answer:reject("[ERROR]Command not found.")
  Local.advance(2000)
  T.eq("nothing goes out", #port.exchanges, 0)
  port.requests[2].answer:resolve({})
  Local.advance(1600)
  T.eq("until the newest is answered and the endpoint is back", port.exchanges, { "PWR?\r" })
end

T.section("A failed newest request sends the writes at once")
do
  local port = newPort()
  port.serial:applySettings(NINE_SIX)
  port.serial:send("PWR?\r")
  port.requests[1].answer:reject("[ERROR]Command not found.")
  Local.advance(10)
  T.eq("the write goes out", port.exchanges, { "PWR?\r" })
end

T.finish()
