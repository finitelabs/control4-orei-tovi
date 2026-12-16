-- Pins how the driver fetches endpoint details (names, per-signal routes, output
-- state), which the status poll does not carry:
--   * one request at a time, so a system with more endpoints than the command
--     queue holds loses none of them and a room selection is not stuck behind them;
--   * every endpoint once after each connect, and again on Refresh Status;
--   * a detail that goes unanswered, or a command queue filled by something else,
--     costs that one detail a poll's delay, not the rest of them.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_details.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local
local log = require("lib.logging")

-- More endpoints than the session's queue of 256 commands.
local SIZE = 130
local POLL_MS = 10 * 1000

local encoders, decoders = {}, {}
for i = 1, SIZE do
  encoders[i] = {}
  decoders[i] = { source = 1 }
end

local h = Fixtures.boot({
  connect = false,
  avSize = { encoders = 4, decoders = 4 },
  emulator = { encoders = encoders, decoders = decoders },
})
local emu = h.emu
-- OnDriverInit sets the log mode from the Log Mode property; turn printing on after it.
log:setLogMode("Print")

--- Detail requests the emulator has received since `from`: how many endpoints
--- they cover, and how many requests there were.
local function detailRequests(from)
  local counts, total = {}, 0
  for i = from + 1, #emu.log do
    local endpoint = emu.log[i]:match("^TOV GET (%u+ %d+) STATUS$")
    if endpoint then
      counts[endpoint] = (counts[endpoint] or 0) + 1
      total = total + 1
    end
  end
  local distinct = 0
  for _ in pairs(counts) do
    distinct = distinct + 1
  end
  return distinct, total
end

--- Checks that every endpoint's detail was fetched. The background sweep adds one
--- request per poll on top.
local function checkAllFetched(name, from)
  local distinct, total = detailRequests(from)
  T.eq(name, distinct, 2 * SIZE)
  T.check(name .. ", and not over and over", total <= 2 * SIZE + 8, total .. " requests")
end

--- Runs fn and returns what the driver logged meanwhile.
local function logged(fn)
  local _, _, output = T.capture(fn)
  return output
end

T.section("First discovery of a large system")
do
  local output = logged(function()
    Local.advance(1000)
    -- A room selection made while the details are still coming in.
    ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
    Local.advance(200)
  end)
  T.eq("the selection is not held up behind them", emu.decoders[1].routes.video, 2)
  local _, soFar = detailRequests(0)
  T.check("and they are still coming in", soFar > 0 and soFar < 2 * SIZE, soFar .. " so far")
  output = output .. logged(function()
    Local.advance(30 * 1000)
  end)
  checkAllFetched("every endpoint's detail is fetched", 0)
  T.excludes("and none is dropped from a full queue", output, "queue is full")
  local names = table.concat(GetCommandParamList("Reboot Endpoint", "Endpoint"), "\n")
  T.contains("names came from them", names, "Decoder 130 - RX130")
end

T.section("Refresh Status")
do
  local from = #emu.log
  local output = logged(function()
    ExecuteCommand("LUA_ACTION", { ACTION = "Refresh_Status" })
    Local.advance(30 * 1000)
  end)
  checkAllFetched("fetches every detail again", from)
  T.excludes("without overflowing the queue", output, "queue is full")
end

T.section("A reconnect")
do
  local from = #emu.log
  local output = logged(function()
    ExecuteCommand("LUA_ACTION", { ACTION = "Reconnect" })
    Local.advance(30 * 1000)
  end)
  checkAllFetched("fetches every detail again", from)
  T.excludes("without overflowing the queue", output, "queue is full")
end

T.section("A detail that goes unanswered")
do
  local realHandle = emu.handle
  local swallowed = false
  emu.handle = function(self, line, conn)
    if line == "TOV GET DEC 002 STATUS" and not swallowed then
      swallowed = true
      return nil
    end
    return realHandle(self, line, conn)
  end
  local from = #emu.log
  ExecuteCommand("LUA_ACTION", { ACTION = "Refresh_Status" })
  Local.advance(3 * POLL_MS)
  emu.handle = realHandle
  T.truthy("one was", swallowed)
  -- The unanswered request never reached the emulator's log; all the others did.
  T.eq("costs the others a poll's delay, not the rest of the catch-up", (detailRequests(from)), 2 * SIZE - 1)
  T.contains("and the driver stays connected", Properties["Driver Status"], "Connected")
end

T.section("A command queue filled by something else")
do
  -- Two routes for every decoder at once are more commands than the queue holds,
  -- while every detail is still wanted.
  local from = #emu.log
  local output = logged(function()
    ExecuteCommand("LUA_ACTION", { ACTION = "Refresh_Status" })
    Local.advance(300)
    for id = 1, SIZE do
      ExecuteCommand("Route", {
        Decoder = string.format("Decoder %d - RX%d", id, id),
        Encoder = "Encoder 2 - TX2",
        Signal = "Video and Audio",
      })
    end
    Local.advance(6 * POLL_MS)
  end)
  T.contains("the queue does fill", output, "queue is full")
  T.eq("every detail is still fetched", (detailRequests(from)), 2 * SIZE)
  local _, refusals = output:gsub("dropping 'TOV GET %u+ %d+ STATUS'", "")
  T.check("without each wanted detail being refused in turn", refusals >= 1 and refusals <= 3, refusals .. " refused")
end
log:setLogMode("")

T.finish()
