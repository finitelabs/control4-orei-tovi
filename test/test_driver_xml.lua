-- Cross-references driver.xml with the handlers driver.lua installs, so a
-- property, action, or programming command can never ship without its handler
-- (or a handler outlive its XML): every OPC handler names a property, every EC
-- handler an action or command and vice versa, every DYNAMIC_LIST parameter has
-- a GCPL list, and every static event and conditional is wired. The events are
-- ids 1-8 and the static conditionals ids 1-3, the whole of the fixed
-- programming surface that driver.xml declares.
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
local EC_TEMPLATE = { suppressDebug = true, SET_UPDATE_SETTING = true }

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

T.section("Events 1-8")
do
  local byId = {}
  for block in eventsXml:gmatch("<event>(.-)</event>") do
    byId[#byId + 1] = block:match("<id>(.-)</id>") .. " " .. block:match("<name>(.-)</name>")
  end
  T.eq("in order", byId, {
    "1 Controller Connected",
    "2 Controller Disconnected",
    "3 Endpoint Offline",
    "4 All Endpoints Online",
    "5 Endpoint Online",
    "6 Endpoint Offline Alert",
    "7 Encoder Signal Changed",
    "8 Decoder Display Changed",
  })
end

T.section("Static conditionals 1-3")
do
  local byId = {}
  for block in conditionalsXml:gmatch("<conditional>(.-)</conditional>") do
    byId[#byId + 1] = table.concat({
      block:match("<id>(.-)</id>"),
      block:match("<name>(.-)</name>"),
      block:match("<type>(.-)</type>"),
      block:match("<true_text>(.-)</true_text>"),
      block:match("<false_text>(.-)</false_text>"),
    }, " ")
  end
  T.eq("in order", byId, {
    "1 CONTROLLER_CONNECTED BOOL Connected Disconnected",
    "2 EVENT_ENDPOINT_SIGNAL BOOL Present Absent",
    "3 EVENT_ENDPOINT_DISPLAY BOOL Connected Disconnected",
  })
  for block in conditionalsXml:gmatch("<conditional>(.-)</conditional>") do
    local name = block:match("<name>(.-)</name>")
    T.contains(name .. " reads as it tests", block:match("<description>(.-)</description>"), "is STRING")
  end
end

T.finish()
