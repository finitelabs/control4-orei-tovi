-- RS-232 pass-through for one endpoint's serial port, behind an RS_232 provider
-- binding that ordinary Control4 serial device drivers bind to.
--
-- Director hands the provider each write as ReceivedFromProxy(binding, "SEND",
-- { data = <base64> }). The port's baud and framing come from the bound driver's
-- own <serialsettings>, pushed to the endpoint with GUEST ON BR/BIT. An offline
-- endpoint refuses them, so they are sent again once it is back, and before any
-- write goes out of a port that still lacks them. They are also sent again when
-- their answer was lost, and when a port that had them turns out to be off.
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

require("lib.utils")

--- How long an endpoint takes to accept guest mode again after GUEST ON: it
--- restarts its guest listener, and refuses an entry meanwhile (about a second).
local LISTENER_RESTART_MS = 1.5 * ONE_SECOND

--- What the controller says of a port that is not set GUEST ON, in its refusal.
local PORT_OFF = "serial guest mode first"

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
--- @field _owed boolean Whether the endpoint still lacks the newest settings, and they are to be sent again.
--- @field _applied boolean Whether the endpoint has taken the settings of the device bound now.
--- @field _settingsFailure string|nil The settings failure last logged as a warning, until the endpoint takes some.
--- @field _settling table|nil The newest settings on their way to the endpoint, if any.
--- @field _restarting table|nil The newest wait for the endpoint to take guest mode again after new settings, if any.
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
  instance._held = {}
  instance._owed = false
  instance._applied = false
  instance._refusalNoted = false
  return instance
end

--- Pushes the bound device driver's serial settings to the endpoint's port.
--- @param settings SerialSettings|nil The settings; nil leaves the port as configured.
function SerialPort:applySettings(settings)
  self._owed = false
  self._applied = false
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
      if self._settling == settling then
        self._settling = nil
        self._applied = true
        local restarting = {}
        self._restarting = restarting
        delay(LISTENER_RESTART_MS):next(function()
          if self._restarting == restarting then
            self._restarting = nil
            self:_release()
          end
        end)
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
        self._owed = Protocol.isOfflineRefusal(err) or err == Session.TIMED_OUT or err == Session.QUEUE_FULL
        self:_release()
      end
    end)
end

--- Sends the settings the endpoint still lacks, if it is reachable.
function SerialPort:retrySettings()
  if self._owed and self._reachable() then
    self._reapply()
  end
end

--- Notes that the endpoint's port is off. One that had taken the settings has lost
--- them, as a decoder replaced under the same number has, so they are sent again.
function SerialPort:noteDisabled()
  if self._applied and not self._settling then
    self._owed = true
  end
end

--- Drops the writes held for new settings, and the settings still to be sent.
function SerialPort:stop()
  self._settling = nil
  self._restarting = nil
  self._owed = false
  self._held = {}
end

--- Sends the writes held for new settings once the endpoint takes guest mode again.
--- @private
function SerialPort:_release()
  if self._settling or self._restarting then
    -- Newer settings are on their way, or have just arrived: what ends that releases
    -- the writes.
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
  if self._settling or self._restarting then
    self._held[#self._held + 1] = bytes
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
        self:_checkRefusal(err.message)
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

--- Has the settings sent again if a write was refused because the port is off.
--- @private
--- @param message string|nil The refusal.
function SerialPort:_checkRefusal(message)
  if tostring(message):find(PORT_OFF, 1, true) then
    self:noteDisabled()
  end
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
      self:_checkRefusal(err)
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
