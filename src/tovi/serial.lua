-- RS-232 pass-through for one endpoint's serial port, behind an RS_232 provider
-- binding that ordinary Control4 serial device drivers bind to.
--
-- Director hands the provider each write as ReceivedFromProxy(binding, "SEND",
-- { data = <base64> }), and the bytes go out of the port with SENDGUEST HEX: one
-- command on the driver's command session, binary safe. The port's baud and
-- framing come from the bound driver's own <serialsettings>, pushed to the
-- endpoint with GUEST ON BR/BIT.
--
-- Pass-through is transmit only. The controller returns what a port receives
-- only in guest mode, which turns its one command line into a pipe to that port
-- and stops it executing commands for every client until EXITGUEST. The driver
-- never enters guest mode.

local log = require("lib.logging")
local Protocol = require("tovi.protocol")
local Session = require("tovi.session")

--- @class SerialPortOptions
--- @field name string Name used for logs.
--- @field kind EndpointKind Endpoint kind.
--- @field id integer Endpoint id.
--- @field request fun(command: string, opts: table): Deferred Queues a command on the command session.

--- @class SerialPort
--- @field _name string Port name.
--- @field _kind EndpointKind Endpoint kind.
--- @field _id integer Endpoint id.
--- @field _request fun(command: string, opts: table): Deferred Command queue.
local SerialPort = {}
SerialPort.__index = SerialPort

--- Creates a serial port.
--- @param opts SerialPortOptions The port options.
--- @return SerialPort port A new port.
function SerialPort:new(opts)
  local instance = setmetatable({}, self)
  instance._name = opts.name
  instance._kind = opts.kind
  instance._id = opts.id
  instance._request = opts.request
  return instance
end

--- Pushes the bound device driver's serial settings to the endpoint's port.
--- @param settings SerialSettings|nil The settings; nil leaves the port as configured.
function SerialPort:applySettings(settings)
  if not settings then
    log:info("%s: the bound device declares no serial settings; leaving the port as configured", self._name)
    return
  end
  local baudIndex = Protocol.baudIndex(settings.baud)
  local bits = Protocol.bitSpec(settings)
  if not baudIndex or not bits then
    log:warn(
      "%s: serial settings %d baud %d%s%d are not supported by the endpoint; leaving the port as is",
      self._name,
      settings.baud,
      settings.dataBits,
      settings.parity,
      settings.stopBits
    )
    return
  end
  self
    ._request(Protocol.guestConfig(self._kind, self._id, baudIndex, bits), {
      key = "guestConfig:" .. self._name,
    })
    :next(function()
      log:info("%s set to %d baud %s", self._name, settings.baud, bits)
    end, function(err)
      log:warn("%s: could not set serial settings: %s", self._name, err)
    end)
end

--- Writes bytes out of the endpoint's port.
--- @param bytes string The bytes.
function SerialPort:send(bytes)
  if bytes == nil or bytes == "" then
    return
  end
  for _, command in ipairs(Protocol.sendGuestHex(self._kind, self._id, bytes)) do
    self._request(command, { priority = Session.Priority.HIGH }):next(nil, function(err)
      log:warn("%s: serial send failed: %s", self._name, err)
    end)
  end
end

return SerialPort
