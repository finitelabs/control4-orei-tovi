-- The driver's connection to the ToVi controller (X4UH-CB), over either Telnet or
-- the controller's rear RS-232 port, with automatic reconnection.
--
-- Network: a TcpTransport to the configured address. Serial: the driver's RS_232
-- consumer binding to a Control4 serial port, written with C4:SendToSerial and
-- fed from ReceivedFromSerial. Either way the bytes go through one Session, so
-- framing, queueing, and timeouts behave identically. That session is the only
-- connection the driver ever makes: the controller has one command line, and a
-- second client on it garbles the first.
--
-- Reconnects back off exponentially (2 s doubling to 1 min) and reset to the
-- floor once the controller answers a command (a prompt alone can come from a
-- controller that executes nothing), or hangs up on being asked to leave guest
-- mode, which only a command line that is reading can do.

local log = require("lib.logging")
local Session = require("tovi.session")
local TcpTransport = require("tovi.tcp")

require("lib.utils")
require("drivers-common-public.global.timer")

--#ifdef DRIVERCENTRAL
local diagnostics = require("lib.diagnostics")
--#endif

--- First reconnect delay.
local RECONNECT_MIN_MS = 2 * ONE_SECOND

--- Reconnect delay ceiling.
local RECONNECT_MAX_MS = ONE_MINUTE

--- @enum ControlMethod
local Method = {
  NETWORK = "Network",
  SERIAL = "Serial",
}

--- @enum ControllerState
local State = {
  NOT_CONFIGURED = "not_configured",
  STOPPED = "stopped",
  WAITING_BINDING = "waiting_binding",
  CONNECTING = "connecting",
  CONNECTED = "connected",
  DISCONNECTED = "disconnected",
}

--- @class ControllerConfig
--- @field method ControlMethod How to reach the controller.
--- @field host string|nil Network: IP address or host name.
--- @field port integer|nil Network: Telnet port.
--- @field serialBinding integer Serial: the driver's RS_232 consumer binding id.

--- @class ControllerOptions
--- @field onReady fun() Called each time the session synchronizes after a (re)connect.
--- @field onState fun(state: ControllerState, detail: string|nil) Called on every state change. While
--- reconnecting, CONNECTING carries the previous attempt's failure as its detail.

--- @class Controller
--- @field _config ControllerConfig Current configuration.
--- @field _onReady fun() Ready callback.
--- @field _onState fun(state: ControllerState, detail: string|nil) State callback.
--- @field _state ControllerState Current state.
--- @field _session Session The command session.
--- @field _tcp TcpTransport The network transport.
--- @field _serialBound boolean Whether the RS_232 consumer binding is bound.
--- @field _backoffMs integer Next reconnect delay.
--- @field _stopped boolean Whether stop() was called (suppresses reconnects).
--- @field _lastError string|nil Why the last connection failed, until one succeeds.
local Controller = {}
Controller.__index = Controller

Controller.Method = Method
Controller.State = State

--- Creates a new controller connection. Call configure() and start() to connect.
--- @param opts ControllerOptions The callbacks.
--- @return Controller controller A new controller connection.
function Controller:new(opts)
  local instance = setmetatable({}, self)
  instance._onReady = opts.onReady
  instance._onState = opts.onState
  instance._state = State.NOT_CONFIGURED
  instance._config = { method = Method.NETWORK, serialBinding = 1 }
  instance._serialBound = false
  instance._backoffMs = RECONNECT_MIN_MS
  instance._stopped = true
  instance._session = Session:new({
    name = "Controller",
    write = function(data)
      instance:_write(data)
    end,
    onReady = function()
      instance._lastError = nil
      instance:_setState(State.CONNECTED)
      instance._onReady()
    end,
    onAnswered = function()
      instance._backoffMs = RECONNECT_MIN_MS
    end,
    onLost = function(reason)
      instance:_dropped(reason)
    end,
  })
  instance._tcp = TcpTransport:new({
    name = "Controller",
    onConnect = function()
      instance._session:open()
    end,
    onData = function(text)
      instance._session:feed(text)
    end,
    raw = function()
      return instance._session:inGuestMode()
    end,
    onClose = function(reason)
      if instance._session:transportLost() then
        -- Hung up on for EXITGUEST: the command line is reading, so do not wait long.
        instance._backoffMs = RECONNECT_MIN_MS
      end
      instance:_dropped(reason)
    end,
  })
  return instance
end

--- Replaces the configuration. Takes effect on the next start().
--- @param config ControllerConfig The configuration.
function Controller:configure(config)
  local old = self._config
  if
    old.method ~= config.method
    or old.host ~= config.host
    or old.port ~= config.port
    or old.serialBinding ~= config.serialBinding
  then
    -- A different controller, or a different way to this one, has refused nothing.
    self._session:forgetRefusal()
  end
  self._config = config
end

--- The current state.
--- @return ControllerState state The state.
function Controller:getState()
  return self._state
end

--- Whether commands can be sent now.
--- @return boolean ready True if the session is synchronized.
function Controller:isReady()
  return self._session:isReady()
end

--- Whether commands are taken: they go out now, or wait for a resync.
--- @return boolean open False while there is no connection.
function Controller:isOpen()
  return self._session:isOpen()
end

--- Number of commands queued or in flight.
--- @return integer count The count.
function Controller:pendingCount()
  return self._session:pendingCount()
end

--- Queues a command. See Session:request().
--- @param command string The command.
--- @param opts table|nil Session request options.
--- @return Deferred result The reply.
function Controller:request(command, opts)
  return self._session:request(command, opts)
end

--- Queues bytes for an endpoint's RS-232 port in guest mode. See Session:exchange().
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @param bytes string What goes out of the port.
--- @param opts table Session exchange options.
--- @return Deferred result Settled once the bytes are written, or not.
function Controller:exchange(kind, id, bytes, opts)
  return self._session:exchange(kind, id, bytes, opts)
end

--- (Re)connects using the current configuration.
function Controller:start()
  log:trace("Controller:start()")
  self:_teardown("Reconnecting")
  self._stopped = false
  self._backoffMs = RECONNECT_MIN_MS
  self._lastError = nil
  self:_connect()
end

--- Disconnects and stops reconnecting.
function Controller:stop()
  log:trace("Controller:stop()")
  self._stopped = true
  self:_teardown("Stopped")
  self:_setState(State.STOPPED)
end

--- Feeds bytes received on the RS_232 binding (from ReceivedFromSerial).
--- @param data string The bytes.
function Controller:feedSerial(data)
  if self._config.method == Method.SERIAL then
    self._session:feed(data)
  end
end

--- Records whether the RS_232 consumer binding is bound, and connects or
--- disconnects accordingly when the control method is serial.
--- @param bound boolean Whether the binding is bound.
function Controller:setSerialBound(bound)
  if self._serialBound == bound then
    return
  end
  self._serialBound = bound
  if self._config.method == Method.SERIAL and not self._stopped then
    self:start()
  end
end

--- @private
function Controller:_connect()
  if self._stopped then
    return
  end
  local config = self._config
  if config.method == Method.SERIAL then
    if not self._serialBound then
      self:_setState(State.WAITING_BINDING)
      return
    end
    self:_setState(State.CONNECTING, self._lastError)
    -- The serial port is always "up"; synchronizing with the controller is the connect.
    self._session:open()
  else
    if IsEmpty(config.host) then
      self:_setState(State.NOT_CONFIGURED)
      return
    end
    self:_setState(State.CONNECTING, self._lastError)
    self._tcp:connect(config.host, config.port or 23)
  end
end

--- @private
--- @param data string Bytes to write.
function Controller:_write(data)
  if self._config.method == Method.SERIAL then
    C4:SendToSerial(self._config.serialBinding, data)
  else
    self._tcp:write(data)
  end
end

--- @private
--- @param reason string Why the session ended.
function Controller:_teardown(reason)
  CancelTimer("ToviReconnect")
  self._session:releaseGuest()
  self._tcp:close()
  self._session:close(reason)
end

--- @private
--- @param reason string Why the connection dropped.
function Controller:_dropped(reason)
  self:_teardown(reason)
  if self._stopped then
    return
  end
  local delay = self._backoffMs
  self._backoffMs = math.min(self._backoffMs * 2, RECONNECT_MAX_MS)
  self._lastError = reason
  self:_setState(State.DISCONNECTED, reason)
  log:info("Controller connection lost (%s); retrying in %d s", reason, math.floor(delay / ONE_SECOND))
  SetTimer("ToviReconnect", delay, function()
    self:_connect()
  end)
end

--- @private
--- @param state ControllerState The new state.
--- @param detail string|nil Extra detail (e.g. the disconnect reason).
function Controller:_setState(state, detail)
  self._state = state
  local ok, err = pcall(self._onState, state, detail)
  if not ok then
    log:error("Controller state handler failed: %s", err)
    --#ifdef DRIVERCENTRAL
    diagnostics:captureError(tostring(err), nil, "ToviController.OnState")
    --#endif
  end
end

return Controller
