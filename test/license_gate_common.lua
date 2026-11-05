-- Shared by the license gate tests: loads the DriverCentral build of the driver against the ToVi emulator, with a
-- fake Cloud driver (test/dc_cloud.lua) answering the real cloud client.

local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local

local M = {}

--- Runs `path` as the DriverCentral build compiles it: a line its directives leave out is blanked.
local function dofileDriverCentral(path)
  local f = assert(io.open(path))
  local lines, stack, including = {}, {}, true
  for line in f:lines() do
    local ifdef, name = line:match("^%s*%-%-%s*#(ifn?def)%s+([%w_]+)%s*$")
    if ifdef then
      stack[#stack + 1] = including
      including = including and (name == "DRIVERCENTRAL") == (ifdef == "ifdef")
    elseif line:match("^%s*%-%-%s*#else%s*$") then
      including = stack[#stack] and not including
    elseif line:match("^%s*%-%-%s*#endif%s*$") then
      including = table.remove(stack)
    end
    lines[#lines + 1] = including and line or ""
  end
  f:close()
  assert(load(table.concat(lines, "\n"), "@" .. path))()
end

--- Loads the driver with the Cloud driver answering `answer` and `pid` as its product, and lets it connect.
--- @param answer table
--- @param pid integer
--- @return table emu The emulator, whose log holds every line the controller heard.
--- @return table net The network, whose clients are every connection the driver opened.
function M.boot(answer, pid)
  require("dc_cloud").answer = answer
  Local.avSize = { encoders = 64, decoders = 64 }
  local configInfo = C4.GetDriverConfigInfo
  function C4:GetDriverConfigInfo(section)
    return section == "version" and "20261104" or configInfo(self, section)
  end
  Fixtures.loadProperties({ ["IP Address"] = "192.168.6.100", ["Cloud Status"] = "", ["Automatic Updates"] = "Off" })
  local emu = Fixtures.emulator({
    encoders = { [1] = { name = "Apple TV" }, [2] = { name = "Cable" } },
    decoders = { [1] = { source = 1, name = "Living Room" }, [2] = { name = "Kitchen" } },
  })
  local net = Fixtures.network(emu)
  require("lib.drivercentral").PRODUCT_ID = pid
  dofileDriverCentral(Fixtures.DRIVER)
  OnDriverInit()
  ShimLateInit()
  Local.advance(3000)
  return emu, net
end

return M
