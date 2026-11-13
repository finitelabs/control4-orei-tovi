-- Pins the TCP transport's read loop: every read is re-armed, even when the
-- handler the text goes to raises, so one bad read never stops the socket.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_tcp.lua)

local T = require("testlib")
require("c4_local")
local TcpTransport = require("tovi.tcp")

--- A C4 TCP client that records its reads and hands its callbacks to the test.
local function fakeClient()
  local client = { reads = 0 }
  function client:OnConnect(fn)
    self.onConnect = fn
    return self
  end
  function client:OnRead(fn)
    self.onRead = fn
    return self
  end
  function client:OnDisconnect(fn)
    self.onDisconnect = fn
    return self
  end
  function client:OnError(fn)
    self.onError = fn
    return self
  end
  function client:ReadUpTo()
    self.reads = self.reads + 1
  end
  function client:Connect()
    return self
  end
  function client:Write() end
  function client:Close() end
  return client
end

T.section("A data handler that raises does not stop the reads")
do
  local client = fakeClient()
  local real = C4.CreateTCPClient
  C4.CreateTCPClient = function()
    return client
  end
  local got = {}
  local transport = TcpTransport:new({
    name = "test",
    onConnect = function() end,
    onData = function(text)
      got[#got + 1] = text
      if text == "bad" then
        error("handler bug")
      end
    end,
    onClose = function() end,
  })
  transport:connect("controller", 23)
  C4.CreateTCPClient = real
  client.onConnect(client)
  T.eq("the connect arms the first read", client.reads, 1)
  local ok
  T.capture(function()
    ok = pcall(client.onRead, client, "bad")
  end)
  T.truthy("the read callback itself does not raise", ok)
  T.eq("the read after a handler error is armed", client.reads, 2)
  client.onRead(client, "good")
  T.eq("the next read reaches the handler", got[#got], "good")
  T.eq("and is armed again", client.reads, 3)
end

T.finish()
