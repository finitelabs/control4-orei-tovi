-- ToVi Test Device: a test-only consumer of the ToVi driver's IR_OUT and RS_232
-- bindings (see driver.xml). Not shipped; deliberately plain DriverWorks Lua.

local IR_BINDING = 1
local SERIAL_BINDING = 2

function ExecuteCommand(strCommand, tParams)
  if strCommand == "LUA_ACTION" and tParams then
    strCommand = tParams.ACTION
  end
  print("ToVi Test Device: " .. tostring(strCommand))
  if strCommand == "PulsePower" then
    C4:SendIR(IR_BINDING, 1)
  elseif strCommand == "HoldVolumeUp" then
    C4:SendIRStart(IR_BINDING, 2)
    C4:SetTimer(1000, function()
      C4:SendIRStop(IR_BINDING, 2)
    end)
  elseif strCommand == "PulseToggle" then
    for _ = 1, 3 do
      C4:SendIR(IR_BINDING, 3)
    end
  elseif strCommand == "SendSerial" then
    C4:SendToSerial(SERIAL_BINDING, "VOL?\r")
  elseif strCommand == "SendSerialBurst" then
    for _, query in ipairs({ "VOL?\r", "PWR?\r", "INP?\r" }) do
      C4:SendToSerial(SERIAL_BINDING, query)
    end
  end
end

local received = 0

--- What the ToVi driver hands back from the port.
function ReceivedFromSerial(idBinding, strData)
  received = received + #strData
  local shown = strData:gsub("[^\32-\126]", function(c)
    return string.format("\\x%02X", c:byte())
  end)
  print("ToVi Test Device: received on binding " .. tostring(idBinding) .. ": " .. shown)
  C4:UpdateProperty("Last Received", shown)
  C4:UpdateProperty("Bytes Received", tostring(received))
end
