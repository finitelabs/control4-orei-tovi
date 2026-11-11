-- A Telnet byte transport to the ToVi controller over a Control4 TCP client.
--
-- Wraps C4:CreateTCPClient (no driver.xml network binding, so nothing touches the
-- controller's shared network-binding pool) and runs every read through the
-- Telnet filter. Callbacks from a socket this transport has since replaced are
-- ignored by identity, so a late disconnect from an old socket can never tear
-- down the new one.

local log = require("lib.logging")
local TelnetFilter = require("tovi.telnet")

require("lib.utils")
require("drivers-common-public.global.timer")

--- How long a connect may take before the attempt is abandoned.
local CONNECT_TIMEOUT_MS = 10 * ONE_SECOND

--- Read size per ReadUpTo; a 64-endpoint status block is a few KB.
local READ_SIZE = 4096

--- @class TcpTransportOptions
--- @field name string Name used for logs and timer ids.
--- @field onConnect fun() Called once the socket is up.
--- @field onData fun(text: string) Called with Telnet-filtered text.
--- @field onClose fun(reason: string) Called when the socket goes down (not after close()).

--- @class TcpTransport
--- @field _name string Transport name.
--- @field _onConnect fun() Connect callback.
--- @field _onData fun(text: string) Data callback.
--- @field _onClose fun(reason: string) Close callback.
--- @field _client table|nil The live C4 TCP client.
--- @field _connected boolean Whether the socket is up.
--- @field _telnet TelnetFilter Telnet filter for this socket.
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
  return instance
end

--- Whether the socket is connected.
--- @return boolean connected True if connected.
function TcpTransport:isConnected()
  return self._connected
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
  client
    :OnConnect(function(socket)
      if socket ~= self._client then
        return
      end
      CancelTimer("ToviTcpConnect:" .. self._name)
      self._connected = true
      socket:ReadUpTo(READ_SIZE)
      self._onConnect()
    end)
    :OnRead(function(socket, data)
      if socket ~= self._client then
        return
      end
      local text, replies = self._telnet:filter(data)
      if replies ~= "" then
        socket:Write(replies)
      end
      if text ~= "" then
        self._onData(text)
      end
      -- The callback above may have closed or replaced the socket.
      if socket == self._client then
        socket:ReadUpTo(READ_SIZE)
      end
    end)
    :OnDisconnect(function(socket)
      if socket ~= self._client then
        return
      end
      self:_closed("Connection closed by the controller")
    end)
    :OnError(function(socket, _code, message)
      if socket ~= self._client then
        return
      end
      self:_closed(message or "Connection error")
    end)
  if client:Connect(host, port) == nil and self._client == client then
    self:_closed("Connection failed")
  end
end

--- Writes bytes to the socket. A 0xFF data byte goes out doubled, as Telnet
--- requires; only bytes for an RS-232 port in guest mode can hold one.
--- @param data string The bytes.
function TcpTransport:write(data)
  if not self._client or not self._connected then
    error("not connected")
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
