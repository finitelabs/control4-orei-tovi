-- Minimal Telnet client-side filter for the ToVi controller's Telnet port.
--
-- The vendor API reference says nothing about option negotiation, so the filter
-- assumes the worst: it strips every IAC sequence (including subnegotiation),
-- refuses every option the server offers or asks for (WILL -> DONT, DO -> WONT),
-- un-doubles escaped 0xFF bytes, and carries a sequence split across reads over
-- to the next one. Refusing ECHO does not stop an X4UH-CB echoing what is typed:
-- it goes on whatever is refused, so the echo is the session's to deal with.
-- Each option is refused once so a chatty server cannot start a reply loop.
-- In guest mode the transport passes reads through unfiltered (pass): the
-- controller sends an endpoint port's bytes as they are, 0xFF undoubled.

local IAC = 255
local DONT = 254
local DO = 253
local WONT = 252
local WILL = 251
local SB = 250

--- @class TelnetFilter
--- @field _pending string Bytes of an IAC sequence that a read split in two.
--- @field _refused table<string, boolean> Options already refused, keyed by verb and option.
local TelnetFilter = {}
TelnetFilter.__index = TelnetFilter

--- Creates a new filter.
--- @return TelnetFilter filter A new filter.
function TelnetFilter:new()
  local instance = setmetatable({}, self)
  instance._pending = ""
  instance._refused = {}
  return instance
end

--- Clears carried-over state, e.g. when the socket is replaced.
function TelnetFilter:reset()
  self._pending = ""
  self._refused = {}
end

--- Strips Telnet commands from received bytes.
--- @param data string The received bytes.
--- @return string text The bytes with every Telnet command removed.
--- @return string replies Bytes to send back to the server (option refusals), possibly empty.
function TelnetFilter:filter(data)
  data = self._pending .. (data or "")
  self._pending = ""
  local out, replies = {}, {}
  local i, n = 1, #data
  while i <= n do
    local iac = data:find("\255", i, true)
    if not iac then
      out[#out + 1] = data:sub(i)
      break
    end
    out[#out + 1] = data:sub(i, iac - 1)
    if iac == n then
      self._pending = data:sub(iac)
      break
    end
    local verb = data:byte(iac + 1)
    if verb == IAC then
      out[#out + 1] = "\255"
      i = iac + 2
    elseif verb >= WILL and verb <= DONT then
      if iac + 2 > n then
        self._pending = data:sub(iac)
        break
      end
      local option = data:byte(iac + 2)
      local key = verb .. ":" .. option
      if (verb == WILL or verb == DO) and not self._refused[key] then
        self._refused[key] = true
        replies[#replies + 1] = string.char(IAC, verb == WILL and DONT or WONT, option)
      end
      i = iac + 3
    elseif verb == SB then
      -- Subnegotiation runs to IAC SE.
      local finish = data:find("\255\240", iac + 2, true)
      if not finish then
        self._pending = data:sub(iac)
        break
      end
      i = finish + 2
    else
      -- Two-byte commands (NOP, GA, AYT, ...) and a stray SE carry no payload.
      i = iac + 2
    end
  end
  return table.concat(out), table.concat(replies)
end

--- Passes received bytes through unchanged, for guest mode.
--- @param data string The received bytes.
--- @return string text The bytes, after any carried over from the last read.
function TelnetFilter:pass(data)
  data = self._pending .. (data or "")
  self._pending = ""
  return data
end

return TelnetFilter
