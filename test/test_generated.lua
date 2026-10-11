-- Pins the driver sizes and their generated AV switch connections:
--   * every size in variants.json has a committed fragment that matches the
--     generator, with exactly its encoder inputs and decoder outputs at the ids the
--     driver decodes, and no fragment exists for a size that is not listed;
--   * driver.xml, driver.c4zproj, and driver.lua carry the placeholders the build
--     substitutes per size, and each size's driver.xml parses once expanded.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_generated.lua)

local T = require("testlib")
local constants = require("constants")

local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "."
local ROOT = HERE .. "/.."

local function read(path)
  local file = io.open(ROOT .. "/" .. path, "r")
  if not file then
    return nil
  end
  local text = file:read("*a")
  file:close()
  return text
end

local generator = dofile(ROOT .. "/tools/generator/gen-connections.lua")
local sizes = generator.sizes()
local driverXml = assert(read("drivers/orei_tovi/driver.xml"))
local c4zproj = assert(read("drivers/orei_tovi/driver.c4zproj"))
local driverLua = assert(read("drivers/orei_tovi/driver.lua"))
local variantsJson = assert(read("drivers/orei_tovi/variants.json"))

T.section("variants.json")
do
  T.check("lists sizes", #sizes >= 1, #sizes)
  local suffixes = {}
  for suffix in variantsJson:gmatch('"suffix"%s*:%s*"([^"]*)"') do
    suffixes[#suffixes + 1] = suffix
  end
  T.eq("one suffix per size", #suffixes, #sizes)
  for i, size in ipairs(sizes) do
    T.eq(size.size .. ": suffix is the size", suffixes[i], size.size)
    T.eq(size.size .. ": name matches counts", size.size, size.encoders .. "x" .. size.decoders)
    T.check(size.size .. ": ids fit the 1000-wide ranges", size.encoders <= 999 and size.decoders <= 999)
  end
  T.contains("one documentation PDF for every size", variantsJson, '"pdf": "OREI ToVi Matrix"')
end

T.section("Generated connections")
do
  local listed = {}
  for _, size in ipairs(sizes) do
    local path = generator.fragmentPath(size.size)
    listed[path:match("[^/]+$")] = true
    local committed = read(path)
    T.check(
      size.size .. ": fragment is committed and current (run make generate)",
      committed == generator.render(size.encoders, size.decoders)
    )
    local names, count = {}, 0
    for block in (committed or ""):gmatch("<connection.-</connection>") do
      local id = tonumber(block:match("<id>(%d+)</id>"))
      names[id] = block:match("<connectionname>(.-)</connectionname>")
      count = count + 1
    end
    T.eq(size.size .. ": count", count, size.encoders + size.decoders)
    T.eq(size.size .. ": encoder 1", names[constants.ENCODER_CONNECTION_BASE + 1], "Encoder 1")
    T.eq(
      size.size .. ": last encoder",
      names[constants.ENCODER_CONNECTION_BASE + size.encoders],
      "Encoder " .. size.encoders
    )
    T.eq(size.size .. ": decoder 1", names[constants.DECODER_CONNECTION_BASE + 1], "Decoder 1")
    T.eq(
      size.size .. ": last decoder",
      names[constants.DECODER_CONNECTION_BASE + size.decoders],
      "Decoder " .. size.decoders
    )
  end
  local listing = assert(io.popen('ls "' .. ROOT .. '/drivers/orei_tovi/generated"'))
  local stray = {}
  for file in listing:lines() do
    if not listed[file] then
      stray[#stray + 1] = file
    end
  end
  listing:close()
  T.eq("no fragment for an unlisted size", stray, {})
end

T.section("Per-size placeholders")
do
  T.contains("driver name", driverXml, "<name>OREI ToVi Matrix (__SIZE__)</name>")
  T.contains("model", driverXml, "<model>ToVi X4UH-CB (__SIZE__)</model>")
  T.contains("inputs counted", driverXml, "<video_consumer_count>__ENCODERS__</video_consumer_count>")
  T.contains("outputs counted", driverXml, "<video_provider_count>__DECODERS__</video_provider_count>")
  T.contains("own fragment spliced in", driverXml, "<!-- #embed generated/connections___SIZE__.xml -->")
  T.contains("package named per size", c4zproj, 'name="orei_tovi___SIZE__"')
  T.contains("DriverCentral file name per size", driverLua, 'DC_FILENAME = "orei_tovi___SIZE__.c4z"')
  T.contains("updater lists every size", driverLua, "-- #variant-filenames orei_tovi")
  -- An unbalanced block does not fail the build: it only prints an error and
  -- lets one distribution's code into the other.
  local opens, closes = 0, 0
  for line in driverLua:gmatch("[^\n]+") do
    if line:match("^%s*%-%-%s*#ifn?def%s") then
      opens = opens + 1
    elseif line:match("^%s*%-%-%s*#endif%s*$") then
      closes = closes + 1
    end
  end
  T.eq("every distribution block is closed and every close has its block", opens, closes)
end

T.section("Each size's driver.xml")
do
  for _, size in ipairs(sizes) do
    local fragment = read(generator.fragmentPath(size.size)) or ""
    local expanded = driverXml
      :gsub("__SIZE__", size.size)
      :gsub("__ENCODERS__", tostring(size.encoders))
      :gsub("__DECODERS__", tostring(size.decoders))
      :gsub("<!%-%- #embed generated/connections_[%w]+%.xml %-%->", function()
        return fragment
      end)
    T.truthy(size.size .. ": parses", C4:ParseXml(expanded))
    T.falsy(size.size .. ": no placeholder left", expanded:match("__%u+__"))
    T.falsy(
      size.size .. ": no static id in the dynamic CONTROL range",
      expanded:match("<id>%d%d</id>") or expanded:match("<id>[1-9]%d%d</id>")
    )
  end
end

T.finish()
