-- Pins the generated AV switch connections: the committed fragment must match
-- the generator, cover exactly MATRIX_SIZE encoders and decoders with the id
-- formula the driver decodes, and actually be spliced into driver.xml.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_generated.lua)

local T = require("testlib")
local constants = require("constants")

local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "."
local ROOT = HERE .. "/.."

local function read(path)
  local file = assert(io.open(ROOT .. "/" .. path, "r"))
  local text = file:read("*a")
  file:close()
  return text
end

local generator = dofile(ROOT .. "/tools/generator/gen-connections.lua")
local committed = read("drivers/orei_tovi/generated/connections.xml")
local driverXml = read("drivers/orei_tovi/driver.xml")

T.section("Generated connections")
do
  T.check("committed fragment is current (run make generate)", generator.render() == committed)
  T.eq("generator size matches the driver", generator.MATRIX_SIZE, constants.MATRIX_SIZE)
  local ids, names = {}, {}
  for block in committed:gmatch("<connection.-</connection>") do
    local id = tonumber(block:match("<id>(%d+)</id>"))
    ids[#ids + 1] = id
    names[id] = block:match("<connectionname>(.-)</connectionname>")
  end
  T.eq("count", #ids, 2 * constants.MATRIX_SIZE)
  T.eq("encoder 1", names[constants.ENCODER_CONNECTION_BASE + 1], "Encoder 1")
  T.eq(
    "last encoder",
    names[constants.ENCODER_CONNECTION_BASE + constants.MATRIX_SIZE],
    "Encoder " .. constants.MATRIX_SIZE
  )
  T.eq("decoder 1", names[constants.DECODER_CONNECTION_BASE + 1], "Decoder 1")
  T.eq(
    "last decoder",
    names[constants.DECODER_CONNECTION_BASE + constants.MATRIX_SIZE],
    "Decoder " .. constants.MATRIX_SIZE
  )
end

T.section("driver.xml")
do
  T.contains("fragment spliced in", driverXml, "<!-- #embed generated/connections.xml -->")
  T.contains(
    "video inputs counted",
    driverXml,
    "<video_consumer_count>" .. constants.MATRIX_SIZE .. "</video_consumer_count>"
  )
  T.contains(
    "video outputs counted",
    driverXml,
    "<video_provider_count>" .. constants.MATRIX_SIZE .. "</video_provider_count>"
  )
  local spliced = driverXml:gsub("<!%-%- #embed generated/connections.xml %-%->", function()
    return committed
  end)
  T.truthy("parses once spliced", C4:ParseXml(spliced))
  T.falsy(
    "no static id in the dynamic CONTROL range",
    spliced:match("<id>%d%d</id>") or spliced:match("<id>[1-9]%d%d</id>")
  )
end

T.finish()
