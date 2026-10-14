-- Replays what an X4UH-CB on firmware 1.10.03 sent one Telnet client at its
-- normal prompt (fixtures/hardware/exchanges.lua) through the Telnet filter and
-- the command session, read by read and with the timing it had, and pins that
-- every command resolves as a person reading the transcript pairs it with its
-- reply: the output between the command's echo and the next prompt. Other
-- clients were on the controller's one command line for some of it, so their
-- blocks are in the stream, ahead of a reply and behind it.
--
-- The replay is keyed on what the session writes, since it is the session, not
-- the client the bytes were first sent to, that decides when a command goes out:
--   * the greeting is fed as it came;
--   * the bare CR the session synchronizes with is answered CR LF and a prompt
--     40 ms later, as a controller answers one;
--   * each command is asked for at the time the client sent it, and when the
--     session writes it, what the controller sent after it is fed at the offsets
--     it had from the client's write;
--   * a prompt that reached the client behind its next command belongs to the
--     reply it ends, and is fed with that reply;
--   * a line the client typed without a CR ends the connection's replay, the
--     session never typing one.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_session_replay.lua)

local T = require("testlib")
local Local = require("c4_local")
local Session = require("tovi.session")
local TelnetFilter = require("tovi.telnet")

local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "."
local connections = dofile(HERE .. "/fixtures/hardware/exchanges.lua")

local PROMPT = "X4UH-CB> "

--- Received text with LF line ends.
local function normalized(text)
  return (text:gsub("\r\n", "\n"):gsub("\r", "\n"))
end

--- Everything one exchange received, as one string.
local function stream(exchange)
  local parts = {}
  for _, read in ipairs(exchange.reads) do
    parts[#parts + 1] = read.text
  end
  return table.concat(parts)
end

--- What a person reads as the reply: the lines between the command's echo and
--- the next prompt, without the empty lines at their head.
local function reading(exchange)
  local text = normalized(stream(exchange))
  local echo = text:find(exchange.command .. "\n", 1, true)
  if not echo then
    return nil
  end
  local body = text:sub(echo + #exchange.command + 1)
  local prompt = body:find(PROMPT, 1, true)
  if not prompt then
    return nil
  end
  local lines = {}
  for line in body:sub(1, prompt - 1):gmatch("(.-)\n") do
    lines[#lines + 1] = line
  end
  while #lines > 0 and lines[1]:match("^%s*$") do
    table.remove(lines, 1)
  end
  return lines
end

--- Splits one connection's records into its greeting and its exchanges.
local function exchangesOf(connection)
  local telnet = TelnetFilter:new()
  local greeting, exchanges = {}, {}
  local current = nil
  for _, record in ipairs(connection) do
    local at, kind, data = record[1], record[2], record[3]
    if kind == "<" then
      local text = telnet:filter(data)
      if text ~= "" and current then
        current.reads[#current.reads + 1] = { at = at, text = text }
      elseif text ~= "" then
        greeting[#greeting + 1] = { at = at, text = text }
      end
    elseif kind == ">" then
      local command = data:match("^(.-)\r\n?$")
      if not command then
        break
      end
      -- What a bare CR drew stays with the exchange it followed.
      if command ~= "" then
        current = { command = command, at = at, reads = {} }
        exchanges[#exchanges + 1] = current
      end
    end
  end
  for index = 2, #exchanges do
    local before, first = exchanges[index - 1], exchanges[index].reads[1]
    if first and normalized(stream(before)):sub(-#PROMPT) ~= PROMPT and first.text:sub(1, #PROMPT) == PROMPT then
      before.reads[#before.reads + 1] = { at = first.at, text = PROMPT }
      first.text = first.text:sub(#PROMPT + 1)
    end
  end
  return greeting, exchanges
end

local replayed, foreign = 0, 0
local named = {}

for index, connection in ipairs(connections) do
  T.section("Connection " .. index)
  local greeting, exchanges = exchangesOf(connection)
  local waiting = {}
  local session
  session = Session:new({
    name = "Replay" .. index,
    write = function(data)
      if data == "\r" then
        C4:SetTimer(40, function()
          session:feed("\r\n" .. PROMPT)
        end)
        return
      end
      local exchange = table.remove(waiting[data] or {}, 1)
      if exchange then
        for _, read in ipairs(exchange.reads) do
          C4:SetTimer(math.max(0, read.at - exchange.at), function()
            session:feed(read.text)
          end)
        end
      end
    end,
  })
  local now = 0
  local function advanceTo(at)
    if at > now then
      Local.advance(at - now)
      now = at
    end
  end
  session:open()
  for _, read in ipairs(greeting) do
    advanceTo(read.at)
    session:feed(read.text)
  end
  for _, exchange in ipairs(exchanges) do
    advanceTo(exchange.at)
    local key = exchange.command .. "\r"
    waiting[key] = waiting[key] or {}
    table.insert(waiting[key], exchange)
    session:request(exchange.command, { timeoutMs = 15000 }):next(function(lines)
      exchange.lines = lines
    end, function(err)
      exchange.err = err
    end)
  end
  Local.advance(30 * 1000)
  for _, exchange in ipairs(exchanges) do
    replayed = replayed + 1
    local want = reading(exchange)
    local text = normalized(stream(exchange))
    if text:sub(1, #exchange.command + 1) ~= exchange.command .. "\n" then
      foreign = foreign + 1
    end
    local wantErr = nil
    for _, line in ipairs(want or {}) do
      wantErr = wantErr or line:match("^%[ERROR%]%s*(.-)%s*$")
    end
    named[exchange.command] = exchange
    if wantErr then
      T.eq(exchange.command .. " is refused in the controller's words", exchange.err, wantErr)
    else
      T.eq(exchange.command .. " resolves with its own reply", { exchange.lines, exchange.err }, { want })
    end
  end
  session:close("Done")
end

T.section("Every exchange, and the two with other clients' blocks in front of the echo")
do
  T.eq("exchanges replayed", replayed, 47)
  T.eq("of them, behind output that was not theirs", foreign, 2)
  -- An unknown command behind two blocks other clients had asked for.
  T.eq(
    "the unknown command behind two other clients' blocks is the one refused",
    named["TOV FOO"].err,
    "Command not found."
  )
  -- The first command on its connection, behind two such blocks as well.
  T.eq(
    "the serial send behind two other clients' blocks, first on its connection, resolves with its own success",
    named["TOV SET DEC 003 SENDGUEST HEX 6B 61 20 30 31 20 66 66 0D"].lines,
    { "[SUCCESS]Set decoder 003 serial guest message success.", "" }
  )
end

T.finish()
