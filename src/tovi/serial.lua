-- RS-232 pass-through for one endpoint's serial port, behind an RS_232 provider
-- binding that ordinary Control4 serial device drivers bind to.
--
-- Director hands the provider each write as ReceivedFromProxy(binding, "SEND",
-- { data = <base64> }); data goes back to the device driver as a SERIAL_DATA
-- notify carrying base64. The port's baud and framing come from the bound
-- driver's own <serialsettings>, pushed to the endpoint with GUEST ON BR/BIT.
--
-- The controller offers two ways to reach the port:
--  * SENDGUEST HEX on the main session: one-shot, transmit only, binary safe.
--    This is the default and needs nothing extra.
--  * GUEST mode: the whole Telnet session becomes a transparent pipe to the port
--    until EXITGUEST. That is the only way replies come back, and it consumes a
--    session, so two-way mode opens a dedicated Telnet session per port (network
--    control only). How many such sessions the controller tolerates is not
--    documented; a session that cannot enter guest mode backs off and retries.

local log = require("lib.logging")
local Protocol = require("tovi.protocol")
local Session = require("tovi.session")
local TcpTransport = require("tovi.tcp")
local TelnetFilter = require("tovi.telnet")

require("lib.utils")
require("drivers-common-public.global.timer")

--- Prompt wait on a fresh guest session.
local GUEST_SYNC_TIMEOUT_MS = 5 * ONE_SECOND

--- Quiet period after the prompt before entering guest mode.
local GUEST_SETTLE_MS = 300

--- A successful GUEST entry prints nothing, so silence for this long means "entered".
local GUEST_ENTER_WAIT_MS = ONE_SECOND

--- Guest session reconnect backoff.
local GUEST_RETRY_MIN_MS = 5 * ONE_SECOND
local GUEST_RETRY_MAX_MS = 2 * ONE_MINUTE

--------------------------------------------------------------------------------
-- GuestLink: a dedicated Telnet session parked in guest mode
--------------------------------------------------------------------------------

--- @class GuestLinkOptions
--- @field name string Name used for logs and timer ids.
--- @field kind EndpointKind Endpoint kind.
--- @field id integer Endpoint id.
--- @field deliver fun(bytes: string) Called with bytes received from the port.

--- @class GuestLink
--- @field _name string Link name.
--- @field _kind EndpointKind Endpoint kind.
--- @field _id integer Endpoint id.
--- @field _deliver fun(bytes: string) Receive callback.
--- @field _transport TcpTransport The session's socket.
--- @field _state string "idle", "connecting", "syncing", "entering", "open", or "waiting".
--- @field _buffer string Text collected while syncing or entering.
--- @field _host string|nil Controller host.
--- @field _port integer|nil Controller port.
--- @field _retryMs integer Next retry delay.
local GuestLink = {}
GuestLink.__index = GuestLink

--- Creates a guest link. It does nothing until start().
--- @param opts GuestLinkOptions The link options.
--- @return GuestLink link A new link.
function GuestLink:new(opts)
  local instance = setmetatable({}, self)
  instance._name = opts.name
  instance._kind = opts.kind
  instance._id = opts.id
  instance._deliver = opts.deliver
  instance._state = "idle"
  instance._buffer = ""
  instance._retryMs = GUEST_RETRY_MIN_MS
  instance._transport = TcpTransport:new({
    name = "Guest:" .. opts.name,
    onConnect = function()
      instance:_onConnect()
    end,
    onData = function(text)
      instance:_onData(text)
    end,
    onClose = function(reason)
      instance:_retry(reason)
    end,
  })
  return instance
end

--- @private
--- @return string id This link's timer id.
function GuestLink:_timerId()
  return "ToviGuest:" .. self._name
end

--- Whether the link is in guest mode and passing bytes.
--- @return boolean open True if open.
function GuestLink:isOpen()
  return self._state == "open"
end

--- Connects (or reconnects) to the controller and enters guest mode.
--- @param host string Controller host.
--- @param port integer Controller Telnet port.
function GuestLink:start(host, port)
  log:trace("GuestLink(%s):start(%s, %s)", self._name, host, port)
  self._host, self._port = host, port
  self._retryMs = GUEST_RETRY_MIN_MS
  self:_connect()
end

--- Leaves guest mode and closes the session.
function GuestLink:stop()
  log:trace("GuestLink(%s):stop()", self._name)
  CancelTimer(self:_timerId())
  if self._state == "open" then
    pcall(self._transport.write, self._transport, Protocol.guestExit() .. "\r")
  end
  self._state = "idle"
  self._transport:close()
end

--- Writes raw bytes to the endpoint's port.
--- @param bytes string The bytes.
--- @return boolean written False when the link is not open.
function GuestLink:write(bytes)
  if self._state ~= "open" then
    return false
  end
  local ok, err = pcall(self._transport.write, self._transport, TelnetFilter.escape(bytes))
  if not ok then
    log:warn("Guest session %s write failed: %s", self._name, err)
    return false
  end
  return true
end

--- @private
function GuestLink:_connect()
  if IsEmpty(self._host) then
    return
  end
  self._state = "connecting"
  self._buffer = ""
  self._transport:connect(self._host, self._port)
end

--- @private
function GuestLink:_onConnect()
  self._state = "syncing"
  self._buffer = ""
  SetTimer(self:_timerId(), GUEST_SYNC_TIMEOUT_MS, function()
    if self._state == "syncing" then
      self._transport:close()
      self:_retry("No prompt on the guest session")
    end
  end)
  self._transport:write("\r")
end

--- @private
--- @param text string Telnet-filtered text.
function GuestLink:_onData(text)
  if self._state == "open" then
    self._deliver(text)
    return
  end
  self._buffer = self._buffer .. text
  if self._state == "syncing" then
    local normalized = self._buffer:gsub("\r\n", "\n"):gsub("\r", "\n")
    local tail = normalized:match("[^\n]*$")
    if Protocol.isPrompt(tail) then
      SetTimer(self:_timerId(), GUEST_SETTLE_MS, function()
        if self._state ~= "syncing" then
          return
        end
        self._state = "entering"
        self._buffer = ""
        SetTimer(self:_timerId(), GUEST_ENTER_WAIT_MS, function()
          if self._state ~= "entering" then
            return
          end
          self._state = "open"
          self._retryMs = GUEST_RETRY_MIN_MS
          self._buffer = ""
          log:info("Two-way serial open for %s", self._name)
        end)
        self._transport:write(Protocol.guestEnter(self._kind, self._id) .. "\r")
      end)
    end
  elseif self._state == "entering" then
    local err = self._buffer:match("%[ERROR%]%s*([^\r\n]*)")
    if err then
      CancelTimer(self:_timerId())
      self._transport:close()
      self:_retry("Controller refused guest mode: " .. err)
    end
  end
end

--- @private
--- @param reason string Why the session ended.
function GuestLink:_retry(reason)
  if self._state == "idle" then
    return
  end
  local delay = self._retryMs
  self._retryMs = math.min(self._retryMs * 2, GUEST_RETRY_MAX_MS)
  self._state = "waiting"
  log:warn("Two-way serial for %s unavailable (%s); retrying in %d s", self._name, reason, delay / ONE_SECOND)
  SetTimer(self:_timerId(), delay, function()
    if self._state == "waiting" then
      self:_connect()
    end
  end)
end

--------------------------------------------------------------------------------
-- SerialPort
--------------------------------------------------------------------------------

--- @class SerialPortOptions
--- @field name string Name used for logs and timer ids.
--- @field kind EndpointKind Endpoint kind.
--- @field id integer Endpoint id.
--- @field request fun(command: string, opts: table): Deferred Queues a command on the main session.
--- @field deliver fun(bytes: string) Delivers received bytes to the bound device driver.

--- @class SerialPort
--- @field _name string Port name.
--- @field _kind EndpointKind Endpoint kind.
--- @field _id integer Endpoint id.
--- @field _request fun(command: string, opts: table): Deferred Main-session command queue.
--- @field _guest GuestLink|nil The two-way session, when enabled.
--- @field _deliver fun(bytes: string) Receive callback.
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
  instance._deliver = opts.deliver
  instance._guest = nil
  return instance
end

--- Pushes the bound device driver's serial settings to the endpoint's port.
--- @param settings SerialSettings|nil The settings; nil leaves the port as configured.
function SerialPort:applySettings(settings)
  if not settings then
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
  if self._guest and self._guest:write(bytes) then
    return
  end
  for _, command in ipairs(Protocol.sendGuestHex(self._kind, self._id, bytes)) do
    self._request(command, { priority = Session.Priority.HIGH }):next(nil, function(err)
      log:warn("%s: serial send failed: %s", self._name, err)
    end)
  end
end

--- Starts or stops the two-way guest session.
--- @param host string|nil Controller host, or nil to stop two-way mode.
--- @param port integer|nil Controller Telnet port.
function SerialPort:setTwoWay(host, port)
  if IsEmpty(host) then
    if self._guest then
      self._guest:stop()
      self._guest = nil
    end
    return
  end
  if not self._guest then
    self._guest = GuestLink:new({
      name = self._name,
      kind = self._kind,
      id = self._id,
      deliver = self._deliver,
    })
  end
  self._guest:start(host, port)
end

--- Whether the two-way session is passing bytes.
--- @return boolean open True if open.
function SerialPort:isTwoWayOpen()
  return self._guest ~= nil and self._guest:isOpen()
end

--- Stops everything (binding removed or driver shutting down).
function SerialPort:stop()
  self:setTwoWay(nil, nil)
end

SerialPort.GuestLink = GuestLink

return SerialPort
