-- Cross-references driver.xml with the handlers driver.lua installs, so a
-- property, action, or programming command can never ship without its handler
-- (or a handler outlive its XML): every OPC handler names a property, every EC
-- handler an action or command and vice versa, every DYNAMIC_LIST parameter has
-- a GCPL list, and every static event and conditional is wired.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_xml.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")

Fixtures.boot({ connect = false })

local file = assert(io.open(Fixtures.DRIVER_XML, "r"))
local xml = file:read("*a")
file:close()
file = assert(io.open(Fixtures.DRIVER, "r"))
local lua = file:read("*a")
file:close()

--- OnPropertyChanged's sanitizing (handlers.lua): non-word runs become "_".
local function opcName(name)
  return (name:gsub("[^%w]+", "_"):gsub("^_+", ""):gsub("_+$", ""))
end

local properties, actions, commands, dynamicParams, events = {}, {}, {}, {}, {}
for block in xml:gmatch("<property>(.-)</property>") do
  properties[opcName(block:match("<name>(.-)</name>"))] = true
end
for block in xml:gmatch("<action>(.-)</action>") do
  actions[block:match("<command>(.-)</command>")] = true
end
local commandsXml = xml:match("<commands>(.-)</commands>") or ""
for block in commandsXml:gmatch("<command>(.-)</command>") do
  local name = block:match("<name>(.-)</name>")
  local ecName = name:gsub("%s+", "_")
  commands[ecName] = true
  for param in block:gmatch("<param>(.-)</param>") do
    if param:match("<type>DYNAMIC_LIST</type>") then
      dynamicParams[#dynamicParams + 1] = { command = name, param = param:match("<name>(.-)</name>") }
    end
  end
end
local eventsXml = xml:match("<events>(.-)</events>") or ""
for name in eventsXml:gmatch("<name>(.-)</name>") do
  events[#events + 1] = name
end

-- Template handlers that exist in every driver regardless of its XML.
local OPC_TEMPLATE = { suppressDebug = true }
local EC_TEMPLATE = { suppressDebug = true }

T.section("Property handlers")
for name, handler in pairs(OPC) do
  if type(handler) == "function" and not OPC_TEMPLATE[name] then
    T.check("OPC." .. name .. " has a property", properties[name] == true)
  end
end

T.section("Actions and commands have handlers")
for command in pairs(actions) do
  T.check("action " .. command, type(EC[command]) == "function")
end
for command in pairs(commands) do
  T.check("command " .. command, type(EC[command]) == "function")
end

T.section("Every handler is reachable")
for name, handler in pairs(EC) do
  if type(handler) == "function" and not EC_TEMPLATE[name] then
    T.check("EC." .. name .. " is an action or command", actions[name] or commands[name])
  end
end

T.section("Dynamic lists")
for _, entry in ipairs(dynamicParams) do
  local list = GetCommandParamList(entry.command, entry.param)
  T.check(entry.command .. " / " .. entry.param .. " has a list", type(list) == "table", tostring(list))
end

T.section("Static events and conditionals")
for _, name in ipairs(events) do
  T.contains("event '" .. name .. "' is fired", lua, '"' .. name .. '"')
end
local conditionalsXml = xml:match("<conditionals>(.-)</conditionals>") or ""
for name in conditionalsXml:gmatch("<name>(.-)</name>") do
  T.check("TC." .. name, type(TC[name]) == "function")
end

T.finish()
