-- Pins the order the system model reports several endpoints in at once, which is
-- the order their events fire: encoders, then decoders, each by number, the way
-- a status block lists them. Decoder 2 comes before Decoder 10 whether the
-- endpoints went offline, vanished from the table, or came due for an alert. An
-- alert for an outage restored after a reload waits until it is read again.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_system_order.lua)

local T = require("testlib")
local System = require("tovi.system")

--- A status block with `count` encoders and decoders, every one reading `online`.
local function status(count, online, skip)
  local block = { encoders = {}, decoders = {} }
  for id = 1, count do
    if not (skip and skip[id]) then
      block.encoders[id] = { online = online }
      block.decoders[id] = { online = online }
    end
  end
  return block
end

--- The offline changes in a change list, as "KIND id".
local function offline(changes)
  local list = {}
  for _, change in ipairs(changes) do
    if change.type == "offline" then
      list[#list + 1] = change.kind .. " " .. change.id
    end
  end
  return list
end

local function names(endpoints)
  local list = {}
  for _, endpoint in ipairs(endpoints) do
    list[#list + 1] = endpoint.kind .. " " .. endpoint.id
  end
  return list
end

local now = 1000000

T.section("Endpoints that vanish from the table")
do
  local system = System:new()
  system:reset()
  system:applyStatus(status(12, true), now)
  local gone = { [2] = true, [10] = true, [11] = true }
  system:applyStatus(status(12, true, gone), now + 10)
  local changes = system:applyStatus(status(12, true, gone), now + 20)
  T.eq(
    "go offline encoders first, each kind by number",
    offline(changes),
    { "ENC 2", "ENC 10", "ENC 11", "DEC 2", "DEC 10", "DEC 11" }
  )
end

T.section("Endpoints that read offline")
do
  local system = System:new()
  system:reset()
  system:applyStatus(status(12, true), now)
  system:applyStatus(status(12, false), now + 10)
  -- All at once is not believed for 15 s.
  local changes = system:applyStatus(status(12, false), now + 30)
  local got = offline(changes)
  T.eq("all twenty-four go offline", #got, 24)
  T.eq("Decoder 2 before Decoder 10", { got[14], got[22] }, { "DEC 2", "DEC 10" })
end

T.section("Offline alerts that come due together")
do
  local system = System:new()
  system:reset()
  system:applyStatus(status(12, true), now)
  local gone = { [3] = true, [12] = true }
  system:applyStatus(status(12, true, gone), now + 10)
  system:applyStatus(status(12, true, gone), now + 20)
  T.eq(
    "encoders first, each kind by number",
    names(system:dueAlerts(now + 3600, 60, 0)),
    { "ENC 3", "ENC 12", "DEC 3", "DEC 12" }
  )
end

T.section("An outage from before a reload")
do
  local system = System:new()
  system:reset()
  system:applyStatus(status(2, true), now)
  local gone = { [2] = true }
  system:applyStatus(status(2, true, gone), now + 10)
  system:applyStatus(status(2, true, gone), now + 20)
  system:save()

  local again = System:new()
  T.eq("is no alert until it is read again", names(again:dueAlerts(now + 3600, 60, 0)), {})
  again:applyStatus(status(2, true, gone), now + 3610)
  T.eq("nor after one reading", names(again:dueAlerts(now + 3610, 60, 0)), {})
  again:applyStatus(status(2, true, gone), now + 3620)
  T.eq("but after two", names(again:dueAlerts(now + 3620, 60, 0)), { "ENC 2", "DEC 2" })
end

T.finish()
