-- A Telnet byte transport to the ToVi controller over a Control4 TCP client.
--
-- Wraps C4:CreateTCPClient (no driver.xml network binding, so nothing touches the
-- controller's shared network-binding pool) and runs every read but those in
-- guest mode through the Telnet filter. Callbacks from a socket this transport
-- has since replaced are ignored by identity, so a late disconnect from an old
-- socket can never tear down the new one.

local log = require("lib.logging")
local TelnetFilter = require("tovi.telnet")

require("lib.utils")
require("drivers-common-public.global.timer")

--#ifdef DRIVERCENTRAL
local diagnostics = require("lib.diagnostics")
--#endif

--- How long a connect may take before the attempt is abandoned.
local CONNECT_TIMEOUT_MS = 10 * ONE_SECOND

--- Read size per ReadUpTo; a 64-endpoint status block is a few KB.
local READ_SIZE = 4096

--- @class TcpTransportOptions
--- @field name string Name used for logs and timer ids.
--- @field onConnect fun() Called once the socket is up.
--- @field onData fun(text: string) Called with Telnet-filtered text.
--- @field onClose fun(reason: string) Called when the socket goes down (not after close()).
--- @field raw (fun(): boolean)|nil Whether reads pass unfiltered (the command line is in guest mode).

--- @class TcpTransport
--- @field _name string Transport name.
--- @field _onConnect fun() Connect callback.
--- @field _onData fun(text: string) Data callback.
--- @field _onClose fun(reason: string) Close callback.
--- @field _client table|nil The live C4 TCP client.
--- @field _connected boolean Whether the socket is up.
--- @field _telnet TelnetFilter Telnet filter for this socket.
--- @field _raw (fun(): boolean)|nil Whether reads pass unfiltered.
local TcpTransport = {}
TcpTransport.__index = TcpTransport

--- Creates a new transport. It does nothing until connect().
--- @param opts TcpTransportOptions The transport options.
--- @return TcpTransport transport A new transport.
function TcpTransport:new(opts)
  local instance = setmetatable({}, self)
  instance._name = opts.name or "TCP"
  instance._onConnect = opts.onConnect
  instance._onData = opts.onData
  instance._onClose = opts.onClose
  instance._client = nil
  instance._connected = false
  instance._telnet = TelnetFilter:new()
  instance._raw = opts.raw
  return instance
end

--- Opens the socket, replacing any existing one.
--- @param host string The controller's IP address or host name.
--- @param port integer The Telnet port.
function TcpTransport:connect(host, port)
  log:trace("TcpTransport(%s):connect(%s, %s)", self._name, host, port)
  self:close()
  self._telnet:reset()
  local client = C4:CreateTCPClient()
  self._client = client
  SetTimer("ToviTcpConnect:" .. self._name, CONNECT_TIMEOUT_MS, function()
    if self._client == client and not self._connected then
      self:_closed("Connection timed out")
    end
  end)
  local function onConnect(socket)
    if socket ~= self._client then
      return
    end
    CancelTimer("ToviTcpConnect:" .. self._name)
    self._connected = true
    socket:ReadUpTo(READ_SIZE)
    self._onConnect()
  end
  local function onRead(socket, data)
    if socket ~= self._client then
      return
    end
    local text, replies
    if self._raw and self._raw() then
      -- In guest mode the controller sends an endpoint port's bytes as they are, 0xFF undoubled.
      text, replies = self._telnet:pass(data), ""
    else
      text, replies = self._telnet:filter(data)
    end
    if replies ~= "" then
      socket:Write(replies)
    end
    if text ~= "" then
      -- An error here must not skip the re-arm below, or the socket stops reading.
      -- A closure, not xpcall's extra arguments: plain Lua 5.1 drops those.
      xpcall(function()
        self._onData(text)
      end, function(err)
        local full = debug.traceback(tostring(err), 2)
        log:error("TcpTransport(%s) data handler failed: %s", self._name, full)
        --#ifdef DRIVERCENTRAL
        diagnostics:captureError(full, nil, "ToviTcp.OnData")
        --#endif
      end)
    end
    -- The callback above may have closed or replaced the socket.
    if socket == self._client then
      socket:ReadUpTo(READ_SIZE)
    end
  end
  local function onDisconnect(socket)
    if socket ~= self._client then
      return
    end
    self:_closed("Connection closed by the controller")
  end
  local function onError(socket, _code, message)
    if socket ~= self._client then
      return
    end
    self:_closed(message or "Connection error")
  end
  --#ifdef DRIVERCENTRAL
  onConnect = diagnostics:wrap(onConnect, "ToviTcp.OnConnect")
  onRead = diagnostics:wrap(onRead, "ToviTcp.OnRead")
  onDisconnect = diagnostics:wrap(onDisconnect, "ToviTcp.OnDisconnect")
  onError = diagnostics:wrap(onError, "ToviTcp.OnError")
  --#endif
  client:OnConnect(onConnect):OnRead(onRead):OnDisconnect(onDisconnect):OnError(onError)
  if client:Connect(host, port) == nil and self._client == client then
    self:_closed("Connection failed")
  end
end

--- Writes bytes to the socket. A 0xFF data byte goes out doubled, as Telnet
--- requires; only bytes for an RS-232 port in guest mode can hold one. With the
--- socket down, as when it drops during guest mode, the bytes are dropped.
--- @param data string The bytes.
function TcpTransport:write(data)
  if not self._client or not self._connected then
    log:debug("TcpTransport(%s) is not connected; nothing written", self._name)
    return
  end
  self._client:Write((data:gsub("\255", "\255\255")))
end

--- Closes the socket without calling onClose.
function TcpTransport:close()
  local client = self._client
  self._client = nil
  self._connected = false
  CancelTimer("ToviTcpConnect:" .. self._name)
  if client then
    pcall(client.Close, client)
  end
end

--- @private
--- @param reason string Why the socket went down.
function TcpTransport:_closed(reason)
  log:debug("TcpTransport(%s) closed: %s", self._name, reason)
  self:close()
  self._onClose(reason)
end

return TcpTransport
