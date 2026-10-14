-- Pins that the programming surface is one fixed set: the same variables, events,
-- and conditionals for 3 encoders and 3 decoders as for every driver size fully
-- populated (so 64+64 and 128+128 among them), and for endpoints beyond the
-- size, both once discovery is over and after every endpoint event has fired.
-- Only the conditionals' lists and the IR and RS-232 bindings grow with the
-- endpoints.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_surface.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local
local JSON = require("JSON")

local file = assert(io.open(Fixtures.DRIVER_XML, "r"))
local xml = file:read("*a")
file:close()
local staticEvents, staticConditionals = {}, {}
for name in (xml:match("<events>(.-)</events>") or ""):gmatch("<name>(.-)</name>") do
  staticEvents[#staticEvents + 1] = name
end
for name in (xml:match("<conditionals>(.-)</conditionals>") or ""):gmatch("<name>(.-)</name>") do
  staticConditionals[#staticConditionals + 1] = name
end

file = assert(io.open(Fixtures.VARIANTS, "r"))
local variants = JSON:decode(file:read("*a")).variants
file:close()

--- What a dealer can program against, as counts and names.
local function surface()
  local variables, dynamic = {}, {}
  for name in pairs(Variables) do
    variables[#variables + 1] = name
  end
  table.sort(variables)
  for _, conditional in pairs(GetConditionals()) do
    dynamic[#dynamic + 1] = conditional.condition_statement
  end
  table.sort(dynamic)
  return {
    variables = table.concat(variables, "|"),
    events = #staticEvents + TableLength(ShimEvents()),
    conditionals = #staticConditionals + #dynamic,
    dynamic = table.concat(dynamic, "|"),
  }
end

--- The endpoint events, each of which must have fired before the surface is measured again.
local ENDPOINT_EVENTS = {
  "Endpoint Offline",
  "Endpoint Online",
  "Endpoint Offline Alert",
  "Encoder Signal Changed",
  "Decoder Display Changed",
  "All Endpoints Online",
}

--- Adds the driver at one size to a system of this many endpoints, waits for its
--- discovery, and measures it; then has endpoints go offline long enough for an
--- alert and come back, and a signal and a display go and come back, and
--- measures it again.
--- @param size { encoders: integer, decoders: integer } The driver size.
--- @param encoders integer The encoder count.
--- @param decoders integer The decoder count.
--- @return table surface The surface once discovery is over.
--- @return table changed The surface after the changes.
--- @return string[] missed Endpoint events that did not fire during the changes.
--- @return integer listed Items in the "Endpoint is online" list.
--- @return integer bound Dynamic bindings.
local function install(size, encoders, decoders)
  local endpoints = { encoders = {}, decoders = {} }
  for id = 1, encoders do
    endpoints.encoders[id] = {}
  end
  for id = 1, decoders do
    endpoints.decoders[id] = { source = (id - 1) % encoders + 1 }
  end
  local h = Fixtures.boot({
    avSize = size,
    emulator = endpoints,
    properties = { ["IP Address"] = "192.168.6.100", ["Offline Alert (Minutes)"] = "1" },
  })
  -- Bindings are added one per 20 ms tick, and the lists 2 s after the last name.
  Local.advance((encoders + decoders) * 40 + 5000)
  local measured = surface()
  local listed = #Fixtures.listItems("Endpoint is online")
  local bound = TableLength(ShimDynamicBindings())

  local emu = h.emu
  Fixtures.clearFires()
  emu:setOnline("ENC", 1, false)
  emu:setOnline("DEC", 1, false)
  emu.encoders[2].signal = false
  emu.decoders[2].hdmi = false
  -- Two polls to report the outage, and a minute from the first for its alert.
  Local.advance(100 * 1000)
  emu:setOnline("ENC", 1, true)
  emu:setOnline("DEC", 1, true)
  emu.encoders[2].signal = true
  emu.decoders[2].hdmi = true
  Local.advance(30 * 1000)
  local changed = surface()
  local missed = {}
  for _, event in ipairs(ENDPOINT_EVENTS) do
    if #Fixtures.firesOf(event) == 0 then
      missed[#missed + 1] = event
    end
  end
  Fixtures.remove(h)
  return measured, changed, missed, listed, bound
end

local baseline, changed, missed, listed, bound = install({ encoders = 64, decoders = 64 }, 3, 3)

T.section("The surface at 3 encoders and 3 decoders")
do
  T.eq("two variables", baseline.variables, "Controller Online|Offline Endpoints")
  T.eq("eight events, all in driver.xml", { baseline.events, #staticEvents }, { 8, 8 })
  T.eq("six conditionals", baseline.conditionals, 6)
  T.eq("three of them listing the endpoints", baseline.dynamic, "Endpoint is offline|Endpoint is online|Event endpoint")
  T.eq("which are all listed", listed, 6)
  T.eq("each with IR and RS-232", bound, 12)
  T.eq("every endpoint event fired during the changes", missed, {})
  T.eq("which left the surface as it was", changed, baseline)
end

T.section("The same surface at every driver size, fully populated, before and after the changes")
for _, variant in ipairs(variants) do
  local encoders, decoders = tonumber(variant.ENCODERS), tonumber(variant.DECODERS)
  local measured, after, unfired, items, bindings =
    install({ encoders = encoders, decoders = decoders }, encoders, decoders)
  T.eq(variant.SIZE .. ": the same variables, events, and conditionals", measured, baseline)
  T.eq(variant.SIZE .. ": every endpoint event fired", unfired, {})
  T.eq(variant.SIZE .. ": and the same after them", after, baseline)
  T.eq(variant.SIZE .. ": every endpoint listed", items, encoders + decoders)
  T.eq(variant.SIZE .. ": and bound", bindings, 2 * (encoders + decoders))
end

T.section("Endpoints beyond the size change nothing either")
do
  local measured, after, unfired, items = install({ encoders = 4, decoders = 4 }, 8, 8)
  T.eq("4x4 with 8 encoders and 8 decoders", measured, baseline)
  T.eq("every endpoint event fired", unfired, {})
  T.eq("and the same after them", after, baseline)
  T.eq("all of them listed", items, 16)
end

T.finish()
