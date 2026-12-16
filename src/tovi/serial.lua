-- RS-232 pass-through for one endpoint's serial port, behind an RS_232 provider
-- binding that ordinary Control4 serial device drivers bind to.
--
-- Director hands the provider each write as ReceivedFromProxy(binding, "SEND",
-- { data = <base64> }). The port's baud and framing come from the bound driver's
-- own <serialsettings>, pushed to the endpoint with GUEST ON BR/BIT. An offline
-- endpoint refuses them, so they are sent again once it is back, and before any
-- write goes out of a port that still lacks them.
--
-- Two-way, the bytes go out in guest mode, which turns the controller's one
-- command line into a pipe to this port for a moment (Session:exchange), and
-- what the port sends back meanwhile goes to the bound driver as SERIAL_DATA.
-- Send only, or where guest mode is refused or the bytes hold EXITGUEST, they go
-- out with SENDGUEST HEX: one command on the command line, binary safe, and
-- nothing comes back.

local log = require("lib.logging")
local Protocol = require("tovi.protocol")
local Session = require("tovi.session")

require("drivers-common-public.global.timer")

--- How long an endpoint takes to accept guest mode again after GUEST ON: it
--- restarts its guest listener, and refuses an entry meanwhile (about a second).
local LISTENER_RESTART_MS = 1500

--- @class SerialPortOptions
--- @field name string Name used for logs.
--- @field kind EndpointKind Endpoint kind.
--- @field id integer Endpoint id.
--- @field request fun(command: string, opts: table): Deferred Queues a command on the command session.
--- @field exchange fun(bytes: string, opts: table): Deferred Queues bytes for the port in guest mode.
--- @field deliver fun(bytes: string) Hands what the port sends back to the bound device driver.
--- @field twoWay fun(): boolean Whether sends go out in guest mode, so replies come back.
--- @field replyWaitMs fun(): integer How long to listen for a reply after each send.
--- @field reachable fun(): boolean Whether the last status listed the endpoint online.
--- @field reapply fun() Calls applySettings with the settings of the device bound now, if there is one.
--- @field configured fun()|nil Called once the port has been set to the bound driver's settings.

--- @class SerialPort
--- @field _name string Port name.
--- @field _kind EndpointKind Endpoint kind.
--- @field _id integer Endpoint id.
--- @field _request fun(command: string, opts: table): Deferred Command queue.
--- @field _exchange fun(bytes: string, opts: table): Deferred Guest-mode queue.
--- @field _deliver fun(bytes: string) Receive callback.
--- @field _twoWay fun(): boolean Two-way setting.
--- @field _replyWaitMs fun(): integer Reply wait setting.
--- @field _reachable fun(): boolean Endpoint state.
--- @field _reapply fun() Settings source.
--- @field _configured fun()|nil Settings callback.
--- @field _refusalNoted boolean Whether a refused guest mode has been logged since one was entered.
--- @field _hexFailure string|nil The SENDGUEST HEX failure last logged as a warning, until a write goes out.
--- @field _owed boolean Whether the endpoint refused the newest settings because it was offline.
--- @field _settingsFailure string|nil The settings failure last logged as a warning, until the endpoint takes some.
--- @field _settling table|nil The newest settings on their way to the endpoint, if any.
--- @field _heldUntil integer When the endpoint accepts guest mode again after new settings (C4:GetTime ms).
--- @field _held string[] Writes held until then, in order.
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
  instance._exchange = opts.exchange
  instance._deliver = opts.deliver
  instance._twoWay = opts.twoWay
  instance._replyWaitMs = opts.replyWaitMs
  instance._reachable = opts.reachable
  instance._reapply = opts.reapply
  instance._configured = opts.configured
  instance._heldUntil = 0
  instance._held = {}
  instance._owed = false
  instance._refusalNoted = false
  return instance
end

--- Pushes the bound device driver's serial settings to the endpoint's port.
--- @param settings SerialSettings|nil The settings; nil leaves the port as configured.
function SerialPort:applySettings(settings)
  self._owed = false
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
  local settling = {}
  self._settling = settling
  self
    ._request(Protocol.guestConfig(self._kind, self._id, baudIndex, bits), {
      key = "guestConfig:" .. self._name,
    })
    :next(function()
      log:info("%s set to %d baud %s", self._name, settings.baud, bits)
      self._settingsFailure = nil
      -- Only the newest settings' answer releases the writes.
      if self._settling == settling then
        self._settling = nil
        self._heldUntil = C4:GetTime() + LISTENER_RESTART_MS
        self:_release()
        if self._configured then
          self._configured()
        end
      end
    end, function(err)
      if err == self._settingsFailure then
        log:debug("%s: could not set serial settings again: %s", self._name, err)
      else
        self._settingsFailure = err
        log:warn("%s: could not set serial settings: %s", self._name, err)
      end
      if self._settling == settling then
        self._settling = nil
        self._owed = Protocol.isOfflineRefusal(err)
        self:_release()
      end
    end)
end

--- Sends the settings the endpoint refused while it was offline, if it is back.
function SerialPort:retrySettings()
  if self._owed and self._reachable() then
    self._reapply()
  end
end

--- Sends the writes held for new settings once the endpoint takes guest mode again.
--- @private
function SerialPort:_release()
  if self._settling then
    -- Newer settings are on their way: their answer releases the writes.
    return
  end
  local wait = self._heldUntil - C4:GetTime()
  if wait > 0 then
    SetTimer("ToviSerialHeld:" .. self._name, wait, function()
      self:_release()
    end)
    return
  end
  local held = self._held
  self._held = {}
  for _, bytes in ipairs(held) do
    self:_write(bytes)
  end
end

--- Writes bytes out of the endpoint's port.
--- @param bytes string The bytes.
function SerialPort:send(bytes)
  if bytes == nil or bytes == "" then
    return
  end
  if self._owed then
    -- The endpoint may be back before a status says so.
    self._reapply()
  end
  if self._settling or #self._held > 0 or C4:GetTime() < self._heldUntil then
    self._held[#self._held + 1] = bytes
    if not self._settling and #self._held == 1 then
      self:_release()
    end
    return
  end
  self:_write(bytes)
end

--- @private
--- @param bytes string The bytes, to go out now.
function SerialPort:_write(bytes)
  if not self._twoWay() then
    self:_sendHex(bytes)
    return
  end
  log:debug("%s -> %s", self._name, Protocol.toHexBytes(bytes))
  self
    ._exchange(bytes, {
      deliver = function(received)
        self:_receive(received)
      end,
      waitMs = self._replyWaitMs(),
      priority = Session.Priority.HIGH,
    })
    :next(function()
      self._refusalNoted = false
    end, function(err)
      if type(err) == "table" and err.refused then
        if not self._refusalNoted then
          self._refusalNoted = true
          log:warn("%s: not sent in guest mode (%s); sending it with no reply", self._name, err.message)
        end
        self:_sendHex(bytes)
      else
        log:warn("%s: serial send failed: %s", self._name, err)
      end
    end)
end

--- @private
--- @param bytes string What the port sent back.
function SerialPort:_receive(bytes)
  log:debug("%s <- %s", self._name, Protocol.toHexBytes(bytes))
  self._deliver(bytes)
end

--- Writes bytes with SENDGUEST HEX, which returns nothing from the port. Firmware
--- that does not know the command rejects every write the same way, so a failure
--- is a warning once and a debug line while it repeats.
--- @private
--- @param bytes string The bytes.
function SerialPort:_sendHex(bytes)
  for _, command in ipairs(Protocol.sendGuestHex(self._kind, self._id, bytes)) do
    self._request(command, { priority = Session.Priority.HIGH }):next(function()
      self._hexFailure = nil
    end, function(err)
      if err == self._hexFailure then
        log:debug("%s: serial send failed again: %s", self._name, err)
      else
        self._hexFailure = err
        log:warn("%s: serial send failed: %s", self._name, err)
      end
    end)
  end
end

return SerialPort
