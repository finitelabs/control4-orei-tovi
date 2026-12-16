-- Pins the serial port's settings and held writes:
--   * what a bound driver sends while new settings are on their way waits until
--     the endpoint takes guest mode again after the newest of them, whichever
--     answer comes first;
--   * settings an offline endpoint refused are sent again once it is back, ahead
--     of anything the bound driver sends, until the endpoint has taken them;
--   * so are settings whose answer was lost, and those of a port that is found off;
--   * the wait is not stretched by a controller's clock that is set back.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_serial.lua)

local T = require("testlib")
local Local = require("c4_local")
local deferred = require("deferred")
local log = require("lib.logging")
local SerialPort = require("tovi.serial")
local Session = require("tovi.session")

local NINE_SIX = { baud = 9600, dataBits = 8, parity = "n", stopBits = 1 }

--- A decoder port whose settings requests the test answers, and whose guest-mode
--- writes it records.
local function newPort()
  local port = { requests = {}, exchanges = {}, reachable = false, settings = NINE_SIX }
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
    reachable = function()
      return port.reachable
    end,
    reapply = function()
      if port.settings then
        port.serial:applySettings(port.settings)
      end
    end,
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

T.section("Newer settings asked for while a write waits out the last")
do
  local port = newPort()
  port.serial:applySettings(NINE_SIX)
  port.requests[1].answer:resolve({})
  port.serial:send("PWR?\r")
  Local.advance(1400)
  port.serial:applySettings(NINE_SIX)
  Local.advance(200)
  T.eq("the write waits for them too", port.exchanges, {})
  port.requests[2].answer:resolve({})
  Local.advance(1499)
  T.eq("and for the endpoint to take guest mode again", port.exchanges, {})
  Local.advance(1)
  T.eq("then it goes out", port.exchanges, { "PWR?\r" })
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

local OFFLINE = "Decoder 001 is offline."

T.section("Settings an offline endpoint refused go out once it is back, and once only")
do
  local port = newPort()
  port.serial:applySettings(NINE_SIX)
  port.serial:retrySettings()
  port.requests[1].answer:reject(OFFLINE)
  port.serial:retrySettings()
  T.eq("not while it is still offline", #port.requests, 1)
  port.reachable = true
  port.serial:retrySettings()
  T.eq("but once it is back", port.requests[2] and port.requests[2].command, "TOV SET DEC 001 GUEST ON BR 5 BIT 8n1")
  port.serial:retrySettings()
  T.eq("one request at a time", #port.requests, 2)
  port.requests[2].answer:reject(OFFLINE)
  port.serial:retrySettings()
  T.eq("again if it is refused again", #port.requests, 3)
  port.requests[3].answer:resolve({})
  port.serial:retrySettings()
  port.reachable = false
  port.serial:retrySettings()
  port.reachable = true
  port.serial:retrySettings()
  T.eq("and no more once the endpoint has them, even after another outage", #port.requests, 3)
end

T.section("Settings refused for another reason are not sent again")
do
  local port = newPort()
  port.reachable = true
  port.serial:applySettings(NINE_SIX)
  port.requests[1].answer:reject('DEC unknow param. Type "HELP" for more reference.')
  port.serial:retrySettings()
  port.serial:send("PWR?\r")
  T.eq("not by a status", #port.requests, 1)
  T.eq("nor by a write, which goes out", port.exchanges, { "PWR?\r" })
end

T.section("A write to a port whose settings were refused waits for them")
do
  local port = newPort()
  port.serial:applySettings(NINE_SIX)
  port.requests[1].answer:reject(OFFLINE)
  -- The endpoint is back, and no status has said so yet.
  port.serial:send("PWR?\r")
  port.serial:send("VOL?\r")
  T.eq("the settings are asked for first", #port.requests, 2)
  T.eq("and the writes held", #port.exchanges, 0)
  port.requests[2].answer:resolve({})
  Local.advance(1400)
  T.eq("until the endpoint has restarted its listener", #port.exchanges, 0)
  Local.advance(200)
  T.eq("then they go out, in order", port.exchanges, { "PWR?\r", "VOL?\r" })
  T.eq("with no further settings", #port.requests, 2)
end

T.section("A write to an endpoint that is still offline is not kept for later")
do
  local port = newPort()
  log:setLogMode("Print")
  local _, _, output = T.capture(function()
    port.serial:applySettings(NINE_SIX)
    port.requests[1].answer:reject(OFFLINE)
    port.serial:send("PWR?\r")
    port.requests[2].answer:reject(OFFLINE)
  end)
  log:setLogMode("")
  local _, warnings = output:gsub("could not set serial settings", "")
  T.eq("the refusal is warned of once", warnings, 1)
  T.eq("it is tried, and fails as it would have", port.exchanges, { "PWR?\r" })
  T.eq("after one more try at the settings", #port.requests, 2)
end

T.section("Settings whose answer was lost, or found no room in the queue, are sent again")
do
  for _, failure in ipairs({ Session.TIMED_OUT, Session.QUEUE_FULL }) do
    local port = newPort()
    port.reachable = true
    port.serial:applySettings(NINE_SIX)
    port.requests[1].answer:reject(failure)
    port.serial:retrySettings()
    T.eq(failure, #port.requests, 2)
    port.requests[2].answer:resolve({})
    port.serial:retrySettings()
    T.eq("once the endpoint has them, no more", #port.requests, 2)
  end
end

T.section("A port that had the settings and turns out to be off")
do
  local port = newPort()
  port.reachable = true
  port.serial:noteDisabled()
  port.serial:retrySettings()
  T.eq("has none to send before the first", #port.requests, 0)
  port.serial:applySettings(NINE_SIX)
  port.serial:noteDisabled()
  port.serial:retrySettings()
  T.eq("nor while they are on their way", #port.requests, 1)
  port.requests[1].answer:resolve({})
  port.serial:noteDisabled()
  port.serial:retrySettings()
  T.eq("gets them again", #port.requests, 2)

  port.serial:applySettings(nil)
  port.serial:noteDisabled()
  port.serial:retrySettings()
  T.eq("but not for a device that declares none", #port.requests, 2)
end

T.section("The wait for the endpoint's listener does not follow the controller's clock")
do
  local realGetTime = C4.GetTime
  local HOUR_MS = 3600 * 1000
  local port = newPort()
  port.serial:applySettings(NINE_SIX)
  port.requests[1].answer:resolve({})
  function C4:GetTime()
    return realGetTime(self) - HOUR_MS
  end
  port.serial:send("ONE\r")
  Local.advance(1600)
  T.eq("set back during the wait", port.exchanges, { "ONE\r" })
  C4.GetTime = realGetTime

  port.serial:applySettings(NINE_SIX)
  port.requests[2].answer:resolve({})
  Local.advance(60 * 1000)
  function C4:GetTime()
    return realGetTime(self) - HOUR_MS
  end
  port.serial:send("TWO\r")
  C4.GetTime = realGetTime
  T.eq("or long after it", port.exchanges, { "ONE\r", "TWO\r" })
end

T.section("Newer settings that fail during that wait")
do
  local port = newPort()
  port.serial:applySettings(NINE_SIX)
  port.requests[1].answer:resolve({})
  Local.advance(200)
  port.serial:send("PWR?\r")
  port.serial:applySettings(NINE_SIX)
  port.requests[2].answer:reject("no")
  T.eq("do not send the write early", #port.exchanges, 0)
  Local.advance(1400)
  T.eq("it goes out when the wait ends", port.exchanges, { "PWR?\r" })
end

T.section("A port that is stopped")
do
  local port = newPort()
  port.serial:applySettings(NINE_SIX)
  port.requests[1].answer:resolve({})
  port.serial:send("PWR ON\r")
  port.serial:stop()
  Local.advance(5000)
  T.eq("drops the write it held", #port.exchanges, 0)
end

T.section("Refused settings are forgotten with the device that asked for them")
do
  local port = newPort()
  port.serial:applySettings(NINE_SIX)
  port.requests[1].answer:reject(OFFLINE)
  port.settings = nil
  port.reachable = true
  port.serial:retrySettings()
  port.serial:send("PWR?\r")
  T.eq("nothing is asked for", #port.requests, 1)
  T.eq("and a programming send goes out at once", port.exchanges, { "PWR?\r" })
end

T.section("Refused settings give way to a device that declares none")
do
  local port = newPort()
  port.serial:applySettings(NINE_SIX)
  port.requests[1].answer:reject(OFFLINE)
  port.serial:applySettings(nil)
  port.reachable = true
  port.serial:retrySettings()
  T.eq("nothing is sent again", #port.requests, 1)
end

T.finish()
