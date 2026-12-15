-- OREI ToVi (X4UH-CB) command-line protocol: command builders and response parsers.
--
-- The controller speaks an ASCII CLI over Telnet or its rear RS-232 port. Every
-- user command starts with "TOV", ends with CR, and is answered with either a
-- [SUCCESS]/[ERROR] line or a data block framed by rows of "=", followed by the
-- "X4UH-CB>" prompt. Nothing is pushed unsolicited, so state comes from polling.
--
-- Everything here is pure (no C4 calls, no I/O) so it can be pinned by tests
-- against the literal responses in the vendor API reference and against the
-- blocks a controller on firmware 1.10.03 printed. The status blocks pad their
-- columns with runs of spaces (and a tab in the Power/IR/Baud row), so the
-- parsers tokenize on whitespace instead of matching whole header strings.

local Protocol = {}

--- The firmware's command buffer, excluding the CR terminator.
--- @type integer
Protocol.MAX_COMMAND_LENGTH = 1998

--- Pronto words that fit one IR SEND after the "TOV SET DEC 001 IR SEND " prefix.
--- @type integer
Protocol.MAX_IR_WORDS = 390

--- Bytes per SENDGUEST HEX command: 30 characters of prefix plus 3 per byte must
--- stay under the command buffer, with headroom.
--- @type integer
Protocol.MAX_SERIAL_CHUNK = 512

--- Endpoint kinds as the API spells them.
--- @enum EndpointKind
Protocol.Kind = {
  ENCODER = "ENC",
  DECODER = "DEC",
}

--- Signals a decoder can take from an encoder, keyed by the SWITCH keyword.
--- @enum Signal
Protocol.Signal = {
  ALL = "ALL",
  VIDEO = "VIDEO",
  AUDIO = "AUDIO",
  IR = "IR",
  RS232 = "RS232",
  USB = "USB",
  CEC = "CEC",
}

--- The EndpointRoutes field each signal is kept in.
--- @type table<Signal, string>
Protocol.SignalField = {
  VIDEO = "video",
  AUDIO = "audio",
  IR = "ir",
  RS232 = "serial",
  USB = "usb",
  CEC = "cec",
}

--- Decoder output resolution codes (TOV SET DEC n OUTPUT RESOLUTION nn), in code order.
--- @type string[]
Protocol.RESOLUTIONS = {
  "Bypass",
  "1080p50",
  "1080p60",
  "720p50",
  "720p60",
  "2160p24",
  "2160p30",
  "2160p50",
  "2160p60",
  "1280x1024",
  "1360x768",
  "1440x900",
  "1680x1050",
  "1920x1200",
}

--- Guest-port baud rates; the API takes the index (0-9), not the rate.
--- @type integer[]
Protocol.BAUD_RATES = { 300, 600, 1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200 }

--- Prefixes of commands that reset, re-address, or disconnect the system. The raw
--- command passthrough refuses them: a stray one can wipe the endpoint map or drop
--- the session the driver depends on.
--- @type string[]
local DENIED_PATTERNS = {
  "^TOV%s+SET%s+RESET",
  "^TOV%s+SET%s+REBOOT",
  "^TOV%s+SET%s+RS232BAUDRATE",
  "^TOV%s+SET%s+NETWORK",
  "^TOV%s+ADD%s+DEV%s+RESET",
  "^TOV%s+SET%s+%a+%s+PRESET",
  "^TOV%s+SET%s+%a+%s+%d+%s+DELETE",
  "^TOV%s+SET%s+%a+%s+%d+%s+RESET",
  "^TOV%s+SET%s+%a+%s+%d+%s+ID%s",
  "^TOV%s+SET%s+%a+%s+%d+%s+GUEST%s*$",
  "^TOV%s+SET%s+%a+%s+%d+%s+NET%s",
  "^TOV%s+SET%s+%a+%s+%d+%s+NETWORK%s",
  "^TOV%s+SET%s+%a+%s+%d+%s+IPMODE",
  "^TOV%s+SET%s+%a+%s+%d+%s+STATIC",
  "^TOV%s+SET%s+%a+%s+%d+%s+LAN",
  "^EXITGUEST",
}

--------------------------------------------------------------------------------
-- Formatting helpers
--------------------------------------------------------------------------------

--- Formats an endpoint, wall, or preset id the way the API documents it (3 digits).
--- @param id integer The id.
--- @return string formatted The zero-padded id.
function Protocol.formatId(id)
  return string.format("%03d", tonumber(id) or 0)
end

--- Converts an "On"/"Off" status token to a boolean.
--- @param token string|nil The token.
--- @return boolean|nil value True for "On", false for "Off", nil for anything else.
function Protocol.onOff(token)
  if token == nil then
    return nil
  end
  local lower = string.lower(token)
  if lower == "on" then
    return true
  elseif lower == "off" then
    return false
  end
  return nil
end

--- Strips the zero padding the controller puts on every IPv4 octet.
--- @param ip string|nil A dotted IPv4 address, e.g. "169.254.010.002".
--- @return string|nil normalized The address without padding, or nil if it is not an address.
function Protocol.normalizeIp(ip)
  if type(ip) ~= "string" or not ip:match("^%d+%.%d+%.%d+%.%d+$") then
    return nil
  end
  return (ip:gsub("%d+", function(octet)
    return tostring(tonumber(octet))
  end))
end

--- Converts a 3-digit endpoint id token to an integer.
--- @param token string|nil The token.
--- @return integer|nil id The id, or nil if the token is not numeric.
local function toId(token)
  if type(token) ~= "string" or not token:match("^%d+$") then
    return nil
  end
  return tonumber(token)
end

--- Splits a line into whitespace-separated tokens, joining "On /Off" style pairs
--- (the controller pads before the slash) into a single "On/Off" token.
--- @param line string The line.
--- @return string[] tokens The tokens.
local function tokenize(line)
  local tokens = {}
  local normalized = line:gsub("%s*/%s*", "/")
  for token in normalized:gmatch("%S+") do
    tokens[#tokens + 1] = token
  end
  return tokens
end

--- Splits a "A/B" pair token into its two halves.
--- @param token string|nil The token.
--- @return string|nil first The first half.
--- @return string|nil second The second half.
local function splitPair(token)
  if token == nil then
    return nil, nil
  end
  return token:match("^([^/]*)/([^/]*)$")
end

--------------------------------------------------------------------------------
-- Command builders
--------------------------------------------------------------------------------

--- The full system status block.
--- @return string command
function Protocol.getStatus()
  return "TOV GET STATUS"
end

--- The detailed status block for one endpoint.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @return string command
function Protocol.getEndpointStatus(kind, id)
  return string.format("TOV GET %s %s STATUS", kind, Protocol.formatId(id))
end

--- Routes one signal (or all of them) from an encoder to a decoder.
--- @param decoder integer The decoder id, or 0 for every decoder.
--- @param encoder integer The encoder id, or 0 for no source.
--- @param signal Signal The signal keyword.
--- @return string command
function Protocol.switch(decoder, encoder, signal)
  return string.format("TOV SET DEC %s SWITCH %s %s", Protocol.formatId(decoder), Protocol.formatId(encoder), signal)
end

--- Turns a decoder's HDMI output on or off.
--- @param decoder integer The decoder id.
--- @param on boolean True to turn the output on.
--- @return string command
function Protocol.decoderOutput(decoder, on)
  return string.format("TOV SET DEC %s OUTPUT %s", Protocol.formatId(decoder), on and "ON" or "OFF")
end

--- Mutes or unmutes a decoder's output.
--- @param decoder integer The decoder id.
--- @param muted boolean True to mute.
--- @return string command
function Protocol.decoderMute(decoder, muted)
  return string.format("TOV SET DEC %s OUTPUT MUTE %s", Protocol.formatId(decoder), muted and "ON" or "OFF")
end

--- Shows or hides the decoder id overlay on its output.
--- @param decoder integer The decoder id.
--- @param on boolean True to show the overlay.
--- @return string command
function Protocol.decoderOsd(decoder, on)
  return string.format("TOV SET DEC %s OUTPUT OSD %s", Protocol.formatId(decoder), on and "ON" or "OFF")
end

--- Sets a decoder's output resolution.
--- @param decoder integer The decoder id.
--- @param code integer The resolution code (0-13, see Protocol.RESOLUTIONS).
--- @return string command
function Protocol.decoderResolution(decoder, code)
  return string.format("TOV SET DEC %s OUTPUT RESOLUTION %02d", Protocol.formatId(decoder), code)
end

--- Puts a decoder in matrix or video-wall mode.
--- @param decoder integer The decoder id.
--- @param videoWall boolean True for video-wall mode.
--- @return string command
function Protocol.decoderMode(decoder, videoWall)
  return string.format("TOV SET DEC %s MODE %s", Protocol.formatId(decoder), videoWall and "VW" or "MX")
end

--- Sends raw CEC bytes out of an endpoint's HDMI port.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @param bytes string Space-separated hex bytes, e.g. "40 04".
--- @return string command
function Protocol.cecSend(kind, id, bytes)
  return string.format("TOV SET %s %s CEC SEND %s", kind, Protocol.formatId(id), bytes)
end

--- Emits an IR code from an endpoint's IR output.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @param words string Space-separated Pronto hex words.
--- @return string command
function Protocol.irSend(kind, id, words)
  return string.format("TOV SET %s %s IR SEND %s", kind, Protocol.formatId(id), words)
end

--- Configures an endpoint's RS-232 guest port.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @param baudIndex integer The baud rate index (0-9, see Protocol.BAUD_RATES).
--- @param bits string Data bits, parity, and stop bits, e.g. "8n1".
--- @return string command
function Protocol.guestConfig(kind, id, baudIndex, bits)
  return string.format("TOV SET %s %s GUEST ON BR %d BIT %s", kind, Protocol.formatId(id), baudIndex, bits)
end

--- Enters transparent serial guest mode for one endpoint's RS-232 port. The
--- controller's one command line then executes nothing: what any client sends
--- goes out of that port, and what the port receives goes to every client,
--- until EXITGUEST. An entry prints only the echo of the command; a refusal
--- prints an [ERROR] line and a prompt.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @return string command
function Protocol.guestEnter(kind, id)
  return string.format("TOV SET %s %s GUEST", kind, Protocol.formatId(id))
end

--- Leaves transparent serial guest mode. In guest mode the controller finds it
--- anywhere in what it is sent, in any letter case, and answers it alone.
--- @return string command
function Protocol.guestExit()
  return "EXITGUEST"
end

--- What a controller in guest mode sends every client when EXITGUEST ends it,
--- between a CR LF in front and one behind, with no prompt.
Protocol.GUEST_EXITED = "[SUCCESS]Exit guest."

--- Whether bytes would end guest mode if they were sent to a port: they hold
--- EXITGUEST in any letter case.
--- @param bytes string The bytes.
--- @return boolean exits True if they do.
function Protocol.hasGuestExit(bytes)
  return bytes:upper():find(Protocol.guestExit(), 1, true) ~= nil
end

--- Builds the SENDGUEST HEX commands that write bytes out of an endpoint's RS-232
--- port, split so no command overruns the controller's buffer.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @param data string The raw bytes.
--- @return string[] commands One command per chunk; empty when data is empty.
function Protocol.sendGuestHex(kind, id, data)
  local commands = {}
  local prefix = string.format("TOV SET %s %s SENDGUEST HEX ", kind, Protocol.formatId(id))
  for offset = 1, #data, Protocol.MAX_SERIAL_CHUNK do
    commands[#commands + 1] = prefix .. Protocol.toHexBytes(data:sub(offset, offset + Protocol.MAX_SERIAL_CHUNK - 1))
  end
  return commands
end

--- Opens or closes one of an endpoint's relays.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @param relay integer The relay number (1 or 2).
--- @param closed boolean True to close the relay.
--- @return string command
function Protocol.relay(kind, id, relay, closed)
  return string.format("TOV SET %s %s RELAY %d %s", kind, Protocol.formatId(id), relay, closed and "CLOSE" or "OPEN")
end

--- Drives one of an endpoint's IO pins (which must be configured as an output).
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @param pin integer The IO pin (1 or 2).
--- @param high boolean True to drive the pin high.
--- @return string command
function Protocol.ioOutput(kind, id, pin, high)
  return string.format("TOV SET %s %s IO %d OUT %d", kind, Protocol.formatId(id), pin, high and 1 or 0)
end

--- Drives one of the controller's GPIO ports.
--- @param gpio integer The port (1-4).
--- @param high boolean True to drive the port high.
--- @return string command
function Protocol.gpioLevel(gpio, high)
  return string.format("TOV SET GPIO %02d LEVEL %s", gpio, high and "High" or "Low")
end

--- Flashes an endpoint's power LED for 90 seconds so it can be found.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @return string command
function Protocol.identify(kind, id)
  return string.format("TOV SET %s %s LED ON 90", kind, Protocol.formatId(id))
end

--- Reboots an endpoint.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @return string command
function Protocol.reboot(kind, id)
  return string.format("TOV SET %s %s REBOOT", kind, Protocol.formatId(id))
end

--- Copies a decoder's display EDID to an encoder.
--- @param encoder integer The encoder id.
--- @param decoder integer The decoder id.
--- @return string command
function Protocol.edidCopy(encoder, decoder)
  return string.format("TOV SET ENC %s EDID COPY %s", Protocol.formatId(encoder), Protocol.formatId(decoder))
end

--- Selects an encoder's audio input.
--- @param encoder integer The encoder id.
--- @param analog boolean True for the analog L/R input, false for HDMI.
--- @return string command
function Protocol.encoderAudioInput(encoder, analog)
  return string.format("TOV SET ENC %s AUDIO INPUT %s", Protocol.formatId(encoder), analog and "ANA" or "HDMI")
end

--- Recalls a stored video wall preset.
--- @param wall integer The wall handle (1-9).
--- @param preset integer The preset (1-9).
--- @return string command
function Protocol.applyWallPreset(wall, preset)
  return string.format("TOV APPLY WALL %02d PRESET %02d", wall, preset)
end

--- Whether a raw command would reset, re-address, or disconnect the system.
--- @param command string The raw command.
--- @return boolean denied True if the passthrough must refuse it.
function Protocol.isDenied(command)
  local upper = string.upper(command or ""):gsub("^%s+", "")
  for _, pattern in ipairs(DENIED_PATTERNS) do
    if upper:match(pattern) then
      return true
    end
  end
  return false
end

--------------------------------------------------------------------------------
-- Responses
--------------------------------------------------------------------------------

--- Whether a line is the controller's prompt (e.g. "X4UH-CB>") and nothing else.
--- The prompt has no newline after it, so two printed back to back land on one
--- line ("X4UH-CB> X4UH-CB> "), which also counts. This is the test for the
--- unterminated tail of the receive buffer; Protocol.frame also finds a prompt
--- where it starts a line in the middle of the buffer, with output behind it.
--- @param line string The line.
--- @return boolean prompt True if the line is one or more prompts.
function Protocol.isPrompt(line)
  local rest = line:match("^%s*(.-)%s*$")
  if rest == "" then
    return false
  end
  while rest ~= "" do
    rest = rest:match("^[%w%-]+>%s*(.*)$")
    if rest == nil then
      return false
    end
  end
  return true
end

--- The shortest typed line that is looked for at the end of a longer line of
--- output. A shorter one, such as the answer to a question, must be the whole line.
--- @type integer
Protocol.ECHO_SUFFIX_MIN = 8

--- The shortest the echo of a longer typed line may have been cut to. The
--- longest echo seen from a controller was 56 characters, and it was whole, so
--- how a longer one comes back is not known: one that stops short of the line
--- still counts, from this many characters on.
--- @type integer
Protocol.ECHO_PREFIX = 48

--- Whether text is the echo of a typed line with nothing in front of it: the
--- line, or text shorter than the line, of ECHO_PREFIX characters or more, that
--- the line starts with, which is the echo cut short. Text as long as the line
--- or longer is the line or it is another command, however much of its start
--- is the same.
--- @param got string The text, trimmed.
--- @param want string What was typed, trimmed.
--- @return boolean echo True if it is.
local function isWholeEcho(got, want)
  return got == want or (#got >= Protocol.ECHO_PREFIX and want:sub(1, #got) == got)
end

--- Splits received text at the prompts in it. A prompt has no newline after it,
--- so whatever the controller prints next lands on the prompt's line: a prompt
--- ends a unit of output wherever a line starts with one, not only at the end.
--- Prompts printed back to back end one unit, as Protocol.isPrompt counts them.
--- What was typed may itself start like a prompt, a command pasted with the
--- prompt it was copied behind: its echo, whole or still arriving, ends nothing.
--- @param buffer string The received text.
--- @param typed string|nil The line whose echo is expected in it, without its terminator.
--- @return string[] bodies The text in front of each prompt, with LF line ends.
--- @return string rest What follows the last prompt: the start of a unit still arriving.
function Protocol.frame(buffer, typed)
  local text = "\n" .. buffer:gsub("\r\n", "\n"):gsub("\r", "\n")
  local want = (typed or ""):match("^%s*(.-)%s*$")
  -- The echo comes once: the prompt behind the reply is a prompt again.
  local echoDue = true
  local function isEcho(at)
    if not echoDue then
      return false
    end
    local word = text:find("[^ \t]", at)
    local lineEnd = text:find("\n", word, true)
    local got = text:sub(word, lineEnd and lineEnd - 1 or -1):gsub("%s+$", "")
    if not lineEnd then
      -- The line is still arriving: it is the echo as far as it has come.
      return want:sub(1, #got) == got
    end
    if isWholeEcho(got, want) then
      echoDue = false
      return true
    end
    return false
  end
  local bodies = {}
  local start, from = 2, 1
  while true do
    local newline, finish = text:find("\n[ \t]*[%w%-]+> ?", from)
    if not newline then
      break
    end
    if isEcho(newline + 1) then
      from = newline + 1
    else
      while true do
        local _, more = text:find("^[ \t]*[%w%-]+> ?", finish + 1)
        if not more or isEcho(finish + 1) then
          break
        end
        finish = more
      end
      bodies[#bodies + 1] = text:sub(start, newline - 1)
      start, from = finish + 1, finish + 1
    end
  end
  local rest = text:sub(start)
  if buffer:sub(-1) == "\r" then
    -- Half of a CR LF: the LF may be in the next read.
    rest = rest:sub(1, -2) .. "\r"
  end
  return bodies, rest
end

--- Whether a line of output is the echo of a line that was typed. With both
--- trimmed, it is when the line of output:
---  * equals what was typed; or
---  * ends with it, what was typed being ECHO_SUFFIX_MIN characters or more:
---    what another client had half typed is in front of it; or
---  * is shorter than what was typed, ECHO_PREFIX characters or more, and what
---    was typed starts with it: the echo was cut short.
--- So a line as long as what was typed or longer is its echo only where it ends
--- with it, and two commands of one length are never each other's echo. A
--- command that is the first ECHO_PREFIX characters or more of a longer one
--- cannot be told from the longer one's echo cut short, and counts as it.
--- @param line string The line of output.
--- @param typed string|nil What was typed, without its terminator.
--- @return boolean echo True if the line is that echo.
function Protocol.isEchoOf(line, typed)
  local want = (typed or ""):match("^%s*(.-)%s*$")
  local got = line:match("^%s*(.-)%s*$")
  if want == "" then
    return false
  end
  if isWholeEcho(got, want) then
    return true
  end
  -- What another client had half typed is on the same line, in front of it.
  return #want >= Protocol.ECHO_SUFFIX_MIN and got:sub(-#want) == want
end

--- Whether output holds the greeting a controller prints when a connection opens.
--- @param lines string[] The output's lines.
--- @return boolean greeting True if one of them is the greeting's title.
function Protocol.isGreeting(lines)
  for _, line in ipairs(lines or {}) do
    if line:match("^%s*Welcome To .+ Terminal Control System%s*$") then
      return true
    end
  end
  return false
end

--- Finds the first [ERROR] line of a response.
--- @param lines string[] The response lines.
--- @return string|nil message The error text after "[ERROR]", or nil when the command succeeded.
function Protocol.responseError(lines)
  for _, line in ipairs(lines or {}) do
    local message = line:match("^%s*%[ERROR%]%s*(.-)%s*$")
    if message then
      return message ~= "" and message or "Unknown error"
    end
  end
  return nil
end

--- Whether a refusal says that the endpoint is offline ("Decoder 001 is offline.").
--- @param err any What a request was rejected with.
--- @return boolean offline
function Protocol.isOfflineRefusal(err)
  return type(err) == "string" and err:find(" is offline", 1, true) ~= nil
end

--- Finds the controller's verdict on a command: the first [SUCCESS] or [ERROR] in
--- a response, with the rest of its line. The verdict need not start the line: a
--- prompt has no newline after it, so one that was already waiting in the receive
--- buffer sits in front of the verdict that follows it.
--- @param lines string[] The response lines.
--- @return string|nil verdict The verdict, trimmed, or nil when the response has neither.
function Protocol.responseVerdict(lines)
  for _, line in ipairs(lines or {}) do
    local verdict = line:match("(%[SUCCESS%].-)%s*$") or line:match("(%[ERROR%].-)%s*$")
    if verdict then
      return verdict
    end
  end
  return nil
end

--- Finds the controller's verdict on EXITGUEST in output that followed it: a
--- [SUCCESS] or [ERROR] that is the first thing the output says, behind nothing
--- but empty lines, prompts and the echo of the token. Every connection is sent
--- the output of every other connection's commands, and that opens with the echo
--- of the command: a verdict further down is the reply to somebody else.
--- @param lines string[] The output's lines.
--- @return string|nil verdict The verdict, trimmed, or nil when the output does not open with one.
function Protocol.exitVerdict(lines)
  for _, line in ipairs(lines or {}) do
    local said = line:match("^%s*(.-)%s*$")
    while true do
      local behind = said:match("^[%w%-]+>%s*(.*)$")
      if not behind then
        break
      end
      said = behind
    end
    if said ~= "" and said ~= Protocol.guestExit() then
      return (said:match("^%[SUCCESS%]") or said:match("^%[ERROR%]")) and said or nil
    end
  end
  return nil
end

--- Whether a response is the RESET confirmation question, which the controller
--- answers on its own prompt and which must be declined.
--- @param lines string[] The response lines.
--- @return boolean question True if the response asks to confirm a reset.
function Protocol.isResetQuestion(lines)
  for _, line in ipairs(lines or {}) do
    if line:find("Sure to RESET", 1, true) then
      return true
    end
  end
  return false
end

--------------------------------------------------------------------------------
-- TOV GET STATUS
--------------------------------------------------------------------------------

--- @class StatusEncoder
--- @field id integer Encoder id.
--- @field type string|nil Product type, e.g. "X4UH-UC-ETX".
--- @field edid string|nil EDID code, e.g. "DF000".
--- @field ip string|nil Video-LAN IP address, without zero padding.
--- @field online boolean|nil Whether the controller can reach the encoder.
--- @field signal boolean|nil Whether the encoder has an input signal.

--- @class StatusDecoder
--- @field id integer Decoder id.
--- @field type string|nil Product type, e.g. "X4UH-KVM-ERX".
--- @field source integer|nil The From column: the decoder's whole route, which a signal pinned on its own does not follow; 0 when there is none.
--- @field ip string|nil Video-LAN IP address, without zero padding.
--- @field online boolean|nil Whether the controller can reach the decoder.
--- @field hdmi boolean|nil Whether a display is connected (hot-plug detect).
--- @field resolution integer|nil Configured output resolution code.
--- @field mode string|nil "MX" (matrix) or "VW" (video wall).

--- @class StatusLanStatic
--- @field ip string|nil IP address.
--- @field gateway string|nil Gateway address.
--- @field mask string|nil Subnet mask.

--- @class StatusLan
--- @field dhcp boolean|nil Whether the port uses DHCP.
--- @field ip string|nil IP address.
--- @field gateway string|nil Gateway address.
--- @field mask string|nil Subnet mask.
--- @field loading boolean True while DHCP is still acquiring an address.
--- @field static StatusLanStatic|nil The static configuration the controller prints under a port that uses DHCP.

--- @class SystemStatus
--- @field firmware string|nil Controller firmware, e.g. "1.10.03(L)".
--- @field power string|nil Controller power state.
--- @field ir string|nil The IR column beside it, "On" or "Off".
--- @field baud integer|nil Rear RS-232 baud rate.
--- @field encoders table<integer, StatusEncoder> Registered encoders by id.
--- @field decoders table<integer, StatusDecoder> Registered decoders by id.
--- @field lan table<string, StatusLan> LAN ports by name ("01_POE", "02_CTRL").
--- @field telnetPort integer|nil Telnet port, nil when Telnet is off.
--- @field ssh string|nil The SSH column as printed; "Off" when SSH is off.
--- @field https string|nil The HTTPS column as printed; "Off" when HTTPS is off.
--- @field macs string[] Controller MAC addresses.
--- @field hostname string|nil mDNS host name.

--- Parses the TOV GET STATUS block.
--- @param lines string[] The response lines.
--- @return SystemStatus|nil status The parsed status, or nil if the block has neither an
--- encoder nor a decoder table (i.e. it is not a status block).
function Protocol.parseStatus(lines)
  --- @type SystemStatus
  local status = { encoders = {}, decoders = {}, lan = {}, macs = {} }
  local section = nil
  local sawTable = false
  --- @type StatusLan|nil
  local lastLan = nil
  for _, rawLine in ipairs(lines or {}) do
    local line = rawLine:gsub("%s+$", "")
    local firmware = line:match("FW Version:%s*(%S+)")
    if firmware then
      status.firmware = firmware
    elseif line:match("^=+$") then
      section = nil
    elseif line:match("^Power%s+IR%s+Baud") then
      section = "power"
    elseif line:match("^ENC%s+Type") then
      section, sawTable = "enc", true
    elseif line:match("^DEC%s+Type") then
      section, sawTable = "dec", true
    elseif line:match("^LAN%s+DHCP") then
      section = "lan"
    elseif line:match("^Telnet%s+SSH") then
      section = "services"
    elseif line:match("^Domain Name") then
      section = "domain"
    elseif line:match("^%s*$") then
      -- Blank lines separate sections but every section starts with its own header.
    elseif section == "power" then
      local tokens = tokenize(line)
      status.power = tokens[1]
      status.ir = tokens[2]
      status.baud = tonumber(tokens[3])
      section = nil
    elseif section == "enc" or section == "dec" then
      local tokens = tokenize(line)
      local id = toId(tokens[1])
      if id then
        -- The NET/<x> pair is the anchor: everything before it is positional
        -- from the left, everything after it from the pair.
        local pairIndex = nil
        for i = 2, #tokens do
          if tokens[i]:match("^[%a%-]+/[%a%-]+$") then
            pairIndex = i
            break
          end
        end
        local net, second = splitPair(pairIndex and tokens[pairIndex])
        local ip = pairIndex and Protocol.normalizeIp(tokens[pairIndex - 1])
        if section == "enc" then
          status.encoders[id] = {
            id = id,
            type = tokens[2],
            edid = pairIndex and pairIndex > 4 and tokens[3] or nil,
            ip = ip,
            online = Protocol.onOff(net),
            signal = Protocol.onOff(second),
          }
        else
          status.decoders[id] = {
            id = id,
            type = tokens[2],
            source = pairIndex and pairIndex > 4 and toId(tokens[3]) or nil,
            ip = ip,
            online = Protocol.onOff(net),
            hdmi = Protocol.onOff(second),
            resolution = pairIndex and tonumber(tokens[pairIndex + 1]) or nil,
            mode = pairIndex and tokens[pairIndex + 2] or nil,
          }
        end
      end
    elseif section == "lan" then
      local name, rest = line:match("^(%d+_%S+)%s+(.*)$")
      local static = line:match("^%s*%(static:%s*(.-)%)")
      if name then
        local tokens = tokenize(rest)
        lastLan = {
          dhcp = Protocol.onOff(tokens[1]),
          ip = Protocol.normalizeIp(tokens[2]),
          gateway = Protocol.normalizeIp(tokens[3]),
          mask = Protocol.normalizeIp(tokens[4]),
          loading = rest:find("Loading", 1, true) ~= nil,
        }
        status.lan[name] = lastLan
      elseif static and lastLan then
        local tokens = tokenize(static)
        lastLan.static = {
          ip = Protocol.normalizeIp(tokens[1]),
          gateway = Protocol.normalizeIp(tokens[2]),
          mask = Protocol.normalizeIp(tokens[3]),
        }
      end
    elseif section == "services" then
      local tokens = tokenize(line)
      status.telnetPort = tonumber(tokens[1])
      status.ssh = tokens[2]
      status.https = tokens[3]
      for _, token in ipairs(tokens) do
        if token:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") then
          status.macs[#status.macs + 1] = token:upper()
        end
      end
      section = nil
    elseif section == "domain" then
      status.hostname = line:match("^%s*(%S+)")
      section = nil
    end
  end
  if not sawTable then
    return nil
  end
  return status
end

--------------------------------------------------------------------------------
-- TOV GET ENC|DEC n STATUS
--------------------------------------------------------------------------------

--- @class EndpointRoutes
--- @field video integer|nil Encoder id for video (0 = none/follow).
--- @field audio integer|nil Encoder id for audio.
--- @field ir integer|nil Encoder id for IR extension.
--- @field serial integer|nil Encoder id for RS-232 extension.
--- @field usb integer|nil Encoder id for USB.
--- @field cec integer|nil Encoder id for CEC.

--- @class EndpointPin
--- @field ioVoltage integer|nil IO voltage (5 or 12).
--- @field ioDirection string|nil "In" or "Out".
--- @field ioLevel integer|nil IO level (0 or 1).
--- @field relay string|nil Relay state, "Open" or "Close".

--- @class EndpointDetail
--- @field id integer Endpoint id.
--- @field type string|nil Product type.
--- @field online boolean|nil Whether the controller can reach the endpoint.
--- @field signal boolean|nil Encoder only: input signal present.
--- @field hpd boolean|nil Decoder only: display connected.
--- @field version string|nil Endpoint firmware.
--- @field edid string|nil Encoder only: EDID code.
--- @field audioInput string|nil Encoder only: "HDMI" or "ANA".
--- @field multicast boolean|nil Multicast enabled.
--- @field mode string|nil Decoder only: "MX" or "VW".
--- @field resolution integer|nil Decoder only: output resolution code.
--- @field rotate integer|nil Decoder only: rotation code (0-3).
--- @field name string|nil Endpoint name (may contain spaces).
--- @field fixed EndpointRoutes|nil Decoder only: pinned per-signal sources.
--- @field selected EndpointRoutes|nil Decoder only: effective per-signal sources.
--- @field videoOutput boolean|nil Decoder only: HDMI output enabled.
--- @field muted boolean|nil Decoder only: output muted.
--- @field fixedArc integer|nil Encoder only: pinned ARC decoder id.
--- @field selectedArc integer|nil Encoder only: effective ARC decoder id.
--- @field sac string|nil "ARC", "CEC", or "Off".
--- @field osp integer|nil Decoder only: the OSP column beside it.
--- @field guestEnabled boolean|nil Whether the RS-232 guest port is enabled.
--- @field guestBaud integer|nil Guest port baud rate.
--- @field guestBits string|nil Guest port framing, e.g. "8n1".
--- @field irVoltage integer|nil IR emitter voltage.
--- @field phy string|nil Network interface, e.g. "Copper".
--- @field pins table<integer, EndpointPin> IO pins and relays.
--- @field ipMode string|nil "Static", "DHCP", ...
--- @field mac string|nil MAC address.
--- @field ip string|nil IP address.
--- @field gateway string|nil Gateway address.
--- @field mask string|nil Subnet mask.

--- Parses a "001 /001 /001 /001 /001 /001" route line.
--- @param line string The line.
--- @return EndpointRoutes|nil routes The routes, or nil if the line does not match.
--- @return string[] rest The tokens after the six ids.
local function parseRoutes(line)
  local tokens = tokenize(line)
  local ids = {}
  for id in (tokens[1] or ""):gmatch("[^/]+") do
    ids[#ids + 1] = toId(id)
  end
  if #ids < 6 then
    return nil, {}
  end
  local rest = {}
  for i = 2, #tokens do
    rest[#rest + 1] = tokens[i]
  end
  return {
    video = ids[1],
    audio = ids[2],
    ir = ids[3],
    serial = ids[4],
    usb = ids[5],
    cec = ids[6],
  },
    rest
end

--- Parses the guest-port triple "Off /9 /8n1" from a token list starting at index.
--- @param record EndpointDetail The record to fill.
--- @param tokens string[] The tokens.
--- @param index integer Index of the first token of the triple.
local function parseGuest(record, tokens, index)
  local enabled, baud, bits = (tokens[index] or ""):match("^([^/]*)/([^/]*)/([^/]*)$")
  record.guestEnabled = Protocol.onOff(enabled)
  record.guestBaud = baud and Protocol.BAUD_RATES[(tonumber(baud) or -1) + 1] or nil
  record.guestBits = bits ~= "" and bits or nil
end

--- Parses the TOV GET ENC|DEC n STATUS block. The firmware documents a single
--- endpoint per block; each id row starts a new record so a multi-endpoint block
--- (broadcast id 000) parses too.
--- @param kind EndpointKind The endpoint kind the block describes.
--- @param lines string[] The response lines.
--- @return table<integer, EndpointDetail> details Records by endpoint id.
function Protocol.parseEndpointStatus(kind, lines)
  local details = {}
  --- @type EndpointDetail|nil
  local current = nil
  local expect = nil
  for _, rawLine in ipairs(lines or {}) do
    local line = rawLine:gsub("%s+$", "")
    local trimmed = line:gsub("^%s+", "")
    -- A name is free text, so an id row can end like the title or hold the
    -- firmware label.
    local mainRow = expect == "main" and trimmed:match("^%d+%s") ~= nil
    if not mainRow and (line:match("^=+$") or trimmed == "" or line:match("FW Version:") or line:match("Info$")) then
      -- Framing, title, and firmware lines carry no endpoint data.
      expect = nil
    elseif trimmed:match("^ID%s+Type") then
      expect = "main"
    elseif trimmed:match("^>>Fix") then
      expect = kind == Protocol.Kind.DECODER and "fixed" or "fixedArc"
    elseif trimmed:match("^>>Sel") then
      expect = kind == Protocol.Kind.DECODER and "selected" or "selectedArc"
    elseif trimmed:match("^>>SAC") then
      expect = "sac"
    elseif trimmed:match("^>>Pin") then
      expect = "pin"
    elseif trimmed:match("^>>IM") then
      expect = "im"
    elseif trimmed:match("^>>IP") then
      expect = "ip"
    elseif trimmed:match("^>>") then
      expect = nil
    elseif expect == "main" and trimmed:match("^%d+%s") then
      local tokens = {}
      for token in trimmed:gmatch("%S+") do
        tokens[#tokens + 1] = token
      end
      local id = toId(tokens[1])
      if id then
        -- Everything after the fixed columns is the name, which may contain spaces.
        local fixedColumns = 8
        local nameStart = 1
        for _ = 1, fixedColumns do
          local _, finish = trimmed:find("%S+%s*", nameStart)
          if not finish then
            nameStart = #trimmed + 1
            break
          end
          nameStart = finish + 1
        end
        local name = trimmed:sub(nameStart):gsub("^%s+", "")
        current = { id = id, type = tokens[2], online = Protocol.onOff(tokens[3]), pins = {} }
        if kind == Protocol.Kind.ENCODER then
          current.signal = Protocol.onOff(tokens[4])
          current.version = tokens[5]
          current.edid = tokens[6]
          current.audioInput = tokens[7]
          current.multicast = Protocol.onOff(tokens[8])
        else
          current.hpd = Protocol.onOff(tokens[4])
          current.version = tokens[5]
          current.mode = tokens[6]
          current.resolution = tonumber(tokens[7])
          current.rotate = tonumber(tokens[8])
        end
        current.name = name ~= "" and name or nil
        details[id] = current
      end
    elseif current and expect == "fixed" then
      local routes, rest = parseRoutes(trimmed)
      current.fixed = routes
      current.multicast = Protocol.onOff(rest[1])
      current.videoOutput = Protocol.onOff(rest[2])
      current.muted = Protocol.onOff(rest[3])
      expect = nil
    elseif current and expect == "selected" then
      current.selected = parseRoutes(trimmed)
      expect = nil
    elseif current and (expect == "fixedArc" or expect == "selectedArc") then
      local arc = toId(trimmed:match("^(%d+)"))
      if expect == "fixedArc" then
        current.fixedArc = arc
      else
        current.selectedArc = arc
      end
      expect = nil
    elseif current and expect == "sac" then
      local tokens = tokenize(trimmed)
      current.sac = tokens[1]
      -- Decoders carry an extra OSP column before the guest triple.
      if kind == Protocol.Kind.DECODER then
        current.osp = tonumber(tokens[2])
        parseGuest(current, tokens, 3)
      else
        parseGuest(current, tokens, 2)
      end
      expect = nil
    elseif current and expect == "pin" then
      local pin, rest = trimmed:match("^%((%d)%)%s+(.*)$")
      if pin then
        local tokens = {}
        for token in rest:gmatch("%S+") do
          tokens[#tokens + 1] = token
        end
        local record = {
          ioVoltage = tonumber(tokens[1]),
          ioDirection = tokens[2],
          ioLevel = tonumber(tokens[3]),
        }
        if #tokens >= 6 then
          current.irVoltage = tonumber(tokens[4])
          record.relay = tokens[5]
          current.phy = tokens[6]
        else
          record.relay = tokens[4]
        end
        current.pins[tonumber(pin)] = record
      end
    elseif current and expect == "im" then
      local mode, mac = trimmed:match("^(%S+)%s+(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)")
      current.ipMode = mode
      current.mac = mac and mac:upper() or nil
      expect = nil
    elseif current and expect == "ip" then
      local tokens = tokenize(trimmed)
      current.ip = Protocol.normalizeIp(tokens[1])
      current.gateway = Protocol.normalizeIp(tokens[2])
      current.mask = Protocol.normalizeIp(tokens[3])
      expect = nil
    end
  end
  return details
end

--------------------------------------------------------------------------------
-- IR
--------------------------------------------------------------------------------

--- The on/off pairs that fit in the longest code the controller accepts.
local MAX_IR_PAIRS = math.floor((Protocol.MAX_IR_WORDS - 4) / 2)

--- Reads how many on/off pairs a raw Pronto code holds. Codes in Pronto's predefined
--- formats (5000, 6000, 900A...) hold no pairs, and nor does one whose header does
--- not match its length.
--- @param words string[] The code's words.
--- @return integer|nil once Pairs sent once per press, or nil when it holds no pairs.
--- @return integer|nil again Pairs that repeat while the button is held.
local function prontoPairs(words)
  local once, again = tonumber(words[3], 16), tonumber(words[4], 16)
  local raw = words[1] == "0000" or words[1] == "0100"
  if not raw or once + again == 0 or #words ~= 4 + 2 * (once + again) then
    return nil, nil
  end
  return once, again
end

--- Joins the copies of a code that one press sends into a single code. A device that
--- needs several copies needs them back to back, as a remote sends them: separate
--- commands leave gaps it takes for the end of the press. As many copies are joined
--- as the controller accepts, and the part sent once per press stays single.
--- @param code string A code from normalizePronto.
--- @param times integer How many copies a press sends.
--- @return string|nil joined The joined code, or nil for a code that holds no pairs.
function Protocol.repeatPronto(code, times)
  local words = {}
  for word in code:gmatch("%S+") do
    words[#words + 1] = word
  end
  local once, again = prontoPairs(words)
  if not once then
    return nil
  end
  local lead = again > 0 and once or 0
  local frame = once + again - lead
  local copies = math.max(1, math.min(times, math.floor((MAX_IR_PAIRS - lead) / frame)))
  local first, last = 5 + 2 * lead, #words
  for _ = 2, copies do
    for index = first, last do
      words[#words + 1] = words[index]
    end
  end
  words[again > 0 and 4 or 3] = string.format("%04X", frame * copies)
  return table.concat(words, " ")
end

--- Validates a Pronto hex code and normalizes it to single-space separated words.
--- @param pattern string|nil The code, e.g. "0000 006D 0000 0022 ...".
--- @return string|nil words The normalized code, or nil when invalid.
--- @return string|nil err Why the code was rejected.
function Protocol.normalizePronto(pattern)
  if type(pattern) ~= "string" then
    return nil, "missing IR code"
  end
  local words = {}
  for word in pattern:gmatch("%S+") do
    if not word:match("^%x%x%x%x$") then
      return nil, string.format("'%s' is not a 4-digit hex word", word)
    end
    words[#words + 1] = word:upper()
  end
  if #words < 4 then
    return nil, "IR code is too short to be a Pronto code"
  end
  if #words > Protocol.MAX_IR_WORDS then
    return nil, string.format("IR code has %d words; the controller accepts at most %d", #words, Protocol.MAX_IR_WORDS)
  end
  return table.concat(words, " "), nil
end

--------------------------------------------------------------------------------
-- Serial
--------------------------------------------------------------------------------

--- @class SerialSettings
--- @field baud integer Baud rate.
--- @field dataBits integer Data bits (5-8).
--- @field parity string "n", "o", or "e".
--- @field stopBits integer Stop bits (1 or 2).

--- Parses a device driver's serialsettings string, e.g. "9600 8 none 1 none 232".
--- @param value string|nil The settings string.
--- @return SerialSettings|nil settings The settings, or nil if they cannot be read.
function Protocol.parseSerialSettings(value)
  if type(value) ~= "string" then
    return nil
  end
  local baud, dataBits, parity, stopBits = value:lower():match("^%s*(%d+)%s+(%d)%s+(%a+)%s+(%d)")
  if not baud then
    return nil
  end
  local parityCode = ({ none = "n", odd = "o", even = "e", n = "n", o = "o", e = "e" })[parity]
  if not parityCode then
    return nil
  end
  return {
    baud = tonumber(baud),
    dataBits = tonumber(dataBits),
    parity = parityCode,
    stopBits = tonumber(stopBits),
  }
end

--- Finds the guest-port baud index for a baud rate.
--- @param baud integer The baud rate.
--- @return integer|nil index The index (0-9), or nil if the controller does not support the rate.
function Protocol.baudIndex(baud)
  for i, rate in ipairs(Protocol.BAUD_RATES) do
    if rate == baud then
      return i - 1
    end
  end
  return nil
end

--- Builds the guest-port framing token, e.g. "8n1".
--- @param settings SerialSettings The settings.
--- @return string|nil bits The token, or nil if the framing is out of range.
function Protocol.bitSpec(settings)
  if settings.dataBits < 5 or settings.dataBits > 8 or (settings.stopBits ~= 1 and settings.stopBits ~= 2) then
    return nil
  end
  return string.format("%d%s%d", settings.dataBits, settings.parity, settings.stopBits)
end

--- Formats bytes as space-separated uppercase hex.
--- @param data string The bytes.
--- @return string hex E.g. "48 65 0D".
function Protocol.toHexBytes(data)
  local out = {}
  for i = 1, #data do
    out[i] = string.format("%02X", data:byte(i))
  end
  return table.concat(out, " ")
end

--- Parses a hex string (with or without separators) into bytes.
--- @param hex string E.g. "48 65 0D", "48650D", or "0x48,0x65".
--- @return string|nil data The bytes, or nil if the string is not hex.
function Protocol.fromHex(hex)
  local digits = (hex or ""):gsub("0[xX]", ""):gsub("[%s,:%-]", "")
  if digits == "" or #digits % 2 ~= 0 or digits:find("%X") then
    return nil
  end
  return (digits:gsub("%x%x", function(byte)
    return string.char(tonumber(byte, 16))
  end))
end

--- Expands the escapes installers type into programming strings: \r, \n, \t, \\,
--- \xHH (hex byte), and \ddd (decimal byte).
--- @param text string The text with escapes.
--- @return string data The bytes.
function Protocol.unescape(text)
  text = text or ""
  local out = {}
  local i = 1
  while i <= #text do
    local char = text:sub(i, i)
    local nextChar = text:sub(i + 1, i + 1)
    local simple = ({ r = "\r", n = "\n", t = "\t", ["\\"] = "\\" })[nextChar]
    local hex = nextChar == "x" and text:match("^%x%x", i + 2)
    local decimal = text:match("^%d%d?%d?", i + 1)
    if char ~= "\\" then
      out[#out + 1] = char
      i = i + 1
    elseif simple then
      out[#out + 1] = simple
      i = i + 2
    elseif hex then
      out[#out + 1] = string.char(tonumber(hex, 16))
      i = i + 4
    elseif decimal and tonumber(decimal) <= 255 then
      out[#out + 1] = string.char(tonumber(decimal))
      i = i + 1 + #decimal
    else
      out[#out + 1] = char
      i = i + 1
    end
  end
  return table.concat(out)
end

return Protocol
