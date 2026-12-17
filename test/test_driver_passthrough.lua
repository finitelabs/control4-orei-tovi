-- Pins IR and RS-232 pass-through, the bindings ordinary Control4 device drivers
-- (TVs, Apple TV, receivers) attach to:
--   * IR arrives as PULSE / START / STOP with an <ircode> or <codes> macro whose
--     Pronto pattern goes out unconverted as "IR SEND", honoring repeat count,
--     delays, macro order, toggle codes (a held button is one press), and a held
--     button until its release or fifteen seconds on the clock;
--   * serial arrives as SEND with base64 data. Two-Way, it goes out in guest
--     mode on the driver's one connection, and what the port sends back reaches
--     the bound driver as SERIAL_DATA; sends queued meanwhile share the stay, a
--     route goes ahead of sends asked before it and waits only until the device
--     has answered, or a third of a second for one that does not, and the
--     command line is given back. Where guest mode is refused, or the bytes hold EXITGUEST, they
--     go out as SENDGUEST HEX. Send Only, they always do, and the controller is
--     never put in guest mode; the driver takes it back out if another client
--     does, from a new connection. The bound driver's <serialsettings> configure
--     the port either way, once the endpoint is there to take them. On controller
--     firmware 1.10.01 serial is always Two-Way, with the property hidden; on any
--     other firmware the property decides. Send Serial goes out the same way,
--     through the endpoint's port. A status poll waits for its turn behind a stay, and is not skipped,
--     however soon a device driver sends again;
--   * RS-232 Follows Video skips a decoder whose port is set up for a bound
--     driver, which the controller would refuse, and says so once;
--   * what a controller refuses is logged and costs nothing else: SENDGUEST on
--     firmware that does not know it, warned of once while it keeps failing;
--   * Send Serial sends nothing when its hex is not hex.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_passthrough.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local
local log = require("lib.logging")

T.section("Serial Pass-Through defaults to Two-Way")
do
  Fixtures.loadProperties()
  T.eq("driver.xml default", Properties["Serial Pass-Through"], "Two-Way")
end

-- Controller firmware the driver has no entry for, where the property decides.
local h = Fixtures.boot({
  properties = { ["IP Address"] = "192.168.6.100" },
  emulator = {
    firmware = "1.11.00(L)",
    encoders = { [1] = {}, [2] = {}, [3] = {} },
    decoders = { [1] = { source = 1 }, [2] = { online = false } },
  },
})
local emu = h.emu

--- Open connections to the controller.
local function connections()
  local open = 0
  for _, client in ipairs(h.net.clients) do
    if client.open then
      open = open + 1
    end
  end
  return open
end

--- Runs fn with logging on and returns what it printed. An error in fn is
--- raised again: swallowed, it would skip the assertions behind it unseen.
local function logged(fn)
  log:setLogMode("Print")
  local ok, err, output = T.capture(fn)
  log:setLogMode("")
  if not ok then
    error(err, 0)
  end
  return output
end

local POWER = "0000 006D 0000 0003 0157 00AC 0015 0016 0015 05EF"
local VOL_UP = "0000 006D 0000 0003 0157 00AC 0015 0040 0015 05EF"
local TOGGLE_A = "0000 0073 0000 0003 0040 0020 0020 0020 0020 0CA6"
-- 34 burst pairs and 2 to repeat, as a TV's NEC code has.
local LONG = "0000 006D 0022 0002 " .. string.rep("0016 0016 ", 35) .. "0016 0400"
local TOGGLE_B = "0000 0073 0000 0003 0040 0020 0020 0040 0020 0CA6"

local function ircode(pattern, extra)
  extra = extra or {}
  return string.format(
    "<ircode><id>1</id><name>CODE</name><transmit>PULSE</transmit><repeatcount>%s</repeatcount>"
      .. "<delayafter>%s</delayafter><pattern>%s</pattern><altpattern>%s</altpattern></ircode>",
    extra.repeatcount or "1",
    extra.delayafter or "0",
    pattern,
    extra.altpattern or ""
  )
end

local function irSentTo(kind, id)
  local sent = {}
  for _, send in ipairs(emu.irSends) do
    if send.kind == kind and send.id == id then
      sent[#sent + 1] = send.words
    end
  end
  return sent
end

local decoderIr = Fixtures.bindingId("Decoder 1 IR")
local encoderIr = Fixtures.bindingId("Encoder 1 IR")
local decoderSerial = Fixtures.bindingId("Decoder 1 RS-232")

T.section("IR PULSE")
do
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER) })
  Local.advance(200)
  T.eq("pattern sent unconverted", irSentTo("DEC", 1), { POWER })
  ReceivedFromProxy(encoderIr, "PULSE", { data = ircode(POWER:lower() .. "\n") })
  Local.advance(200)
  T.eq("encoder output, normalized", irSentTo("ENC", 1), { POWER })
end

T.section("IR repeat count")
do
  local POWER_PAIRS = " 0157 00AC 0015 0016 0015 05EF"
  emu.irSends = {}
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER, { repeatcount = "3" }) })
  Local.advance(500)
  T.eq("the copies go out as one code", irSentTo("DEC", 1), { "0000 006D 0000 0009" .. POWER_PAIRS:rep(3) })
  emu.irSends = {}
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER, { repeatcount = "0" }) })
  Local.advance(500)
  T.eq("repeat 0 still sends once", irSentTo("DEC", 1), { POWER })
  emu.irSends = {}
  Properties["Honor IR Repeat Count"] = "No"
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER, { repeatcount = "3" }) })
  Local.advance(500)
  T.eq("repeat ignored when told to", irSentTo("DEC", 1), { POWER })
  Properties["Honor IR Repeat Count"] = "Yes"
  emu.irSends = {}
  ReceivedFromProxy(decoderIr, "START", { data = ircode(POWER, { repeatcount = "2" }) })
  Local.advance(400)
  ReceivedFromProxy(decoderIr, "STOP", {})
  Local.advance(400)
  local held = irSentTo("DEC", 1)
  T.check("a held button repeats", #held >= 2, #held .. " sends")
  T.eq("with every copy each time", held[#held], "0000 006D 0000 0006" .. POWER_PAIRS:rep(2))
  emu.irSends = {}
  local RC5 = "5000 0073 0000 0001 0005 000C"
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(RC5, { repeatcount = "3" }) })
  Local.advance(500)
  T.eq("a code in a predefined format is sent three times", irSentTo("DEC", 1), { RC5, RC5, RC5 })
end

T.section("IR codes that cannot be sent")
do
  emu.irSends = {}
  local tooLong = "0000 006D 0000 00FA" .. (" 0030 0010"):rep(250)
  local output = logged(function()
    ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(tooLong) })
    ReceivedFromProxy(decoderIr, "PULSE", { data = "0000 006D 0000" })
    ReceivedFromProxy(encoderIr, "PULSE", {})
    Local.advance(500)
    emu:setOnline("DEC", 1, false)
    ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER) })
    Local.advance(500)
  end)
  emu:setOnline("DEC", 1, true)
  Local.advance(1000)
  T.contains("too long", output, "Decoder 1 IR: cannot send IR code 'CODE': IR code has 504 words")
  T.contains("not a code", output, "Decoder 1 IR: cannot send an IR code: IR code is too short")
  T.contains("no code", output, "Encoder 1 IR: the bound device sent no IR code")
  T.contains("offline", output, "IR send on Decoder 1 IR failed: Decoder 001 is offline")
  T.eq("none goes out", { irSentTo("DEC", 1), irSentTo("ENC", 1) }, { {}, {} })
end

T.section("IR macro order and delays")
do
  emu.irSends = {}
  local macro = "<codes>" .. ircode(POWER) .. "<delay>1000</delay>" .. ircode(VOL_UP) .. "</codes>"
  ReceivedFromProxy(decoderIr, "PULSE", { data = macro })
  Local.advance(500)
  T.eq("first code before the delay", irSentTo("DEC", 1), { POWER })
  Local.advance(1000)
  T.eq("second code after it", irSentTo("DEC", 1), { POWER, VOL_UP })
end

T.section("IR presses queue in order")
do
  emu.irSends = {}
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER, { delayafter = "300" }) })
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(VOL_UP) })
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER) })
  Local.advance(2000)
  T.eq("in order", irSentTo("DEC", 1), { POWER, VOL_UP, POWER })
end

T.section("IR toggle codes alternate per press")
do
  emu.irSends = {}
  for _ = 1, 3 do
    ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(TOGGLE_A, { altpattern = TOGGLE_B }) })
  end
  Local.advance(1000)
  local sent = irSentTo("DEC", 1)
  T.check("alternates", sent[1] ~= sent[2] and sent[1] == sent[3], table.concat(sent, " / "))
end

T.section("IR hold until release")
do
  emu.irSends = {}
  ReceivedFromProxy(decoderIr, "START", { data = ircode(VOL_UP) })
  Local.advance(1000)
  local held = #irSentTo("DEC", 1)
  T.check("repeats while held", held >= 4, held .. " sends")
  ReceivedFromProxy(decoderIr, "STOP", { data = ircode(VOL_UP) })
  Local.advance(1000)
  local after = #irSentTo("DEC", 1)
  T.check("stops on release", after <= held + 1, after .. " sends after release")
  -- A STOP with no data still releases.
  emu.irSends = {}
  ReceivedFromProxy(decoderIr, "FORCE_START", { data = ircode(VOL_UP) })
  Local.advance(400)
  ReceivedFromProxy(decoderIr, "FORCE_STOP", {})
  Local.advance(400)
  local count = #irSentTo("DEC", 1)
  Local.advance(2000)
  T.eq("force stop releases", #irSentTo("DEC", 1), count)
end

T.section("IR toggle code after a hold")
do
  emu.irSends = {}
  ReceivedFromProxy(decoderIr, "START", { data = ircode(TOGGLE_A, { altpattern = TOGGLE_B }) })
  Local.advance(1000)
  ReceivedFromProxy(decoderIr, "STOP", { data = ircode(TOGGLE_A, { altpattern = TOGGLE_B }) })
  Local.advance(1000)
  local held = irSentTo("DEC", 1)
  local same = #held >= 4
  for _, words in ipairs(held) do
    same = same and words == held[1]
  end
  T.check("the toggle stays put while the button is held", same, #held .. " sends")
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(TOGGLE_A, { altpattern = TOGGLE_B }) })
  Local.advance(500)
  local sent = irSentTo("DEC", 1)
  T.neq("and flips for the next press, so it is not read as the same press", sent[#sent], held[1])
end

T.section("IR hold safety cap")
do
  emu.irSends = {}
  ReceivedFromProxy(decoderIr, "START", { data = ircode(VOL_UP) })
  Local.advance(60 * 1000)
  local count = #irSentTo("DEC", 1)
  Local.advance(10 * 1000)
  T.eq("gave up without a STOP", #irSentTo("DEC", 1), count)
  T.check("but held for a while first", count > 20, count .. " sends")
end

T.section("IR hold safety cap when sends are slow")
do
  -- Each send takes two and a half seconds, far longer than the gap between sends.
  emu.irSends = {}
  emu.answerDelayMs = 2500
  ReceivedFromProxy(decoderIr, "START", { data = ircode(VOL_UP) })
  Local.advance(20 * 1000)
  emu.answerDelayMs = 0
  Local.advance(5 * 1000)
  local held = #irSentTo("DEC", 1)
  T.check("it repeated while it could", held >= 4, held .. " sends")
  Local.advance(60 * 1000)
  T.eq("and ended on the clock, not after a hundred slow sends", #irSentTo("DEC", 1), held)
  emu.irSends = {}
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER) })
  Local.advance(500)
  T.eq("and the output takes the next code", irSentTo("DEC", 1), { POWER })
end

T.section("IR SEND answered after three and a half seconds")
do
  -- An X4UH-CB answers most codes about three seconds after the command.
  emu.irSends = {}
  emu.answerDelayMs = 3500
  local output = logged(function()
    ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER) })
    ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(VOL_UP) })
    ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER) })
    Local.advance(12 * 1000)
  end)
  emu.answerDelayMs = 0
  T.eq("every code goes out, in order", irSentTo("DEC", 1), { POWER, VOL_UP, POWER })
  T.excludes("none is taken for a controller that stopped answering", output, "did not answer")
  T.eq("on the one connection", connections(), 1)
end

T.section("IR hold safety cap when the clock is set back")
do
  emu.irSends = {}
  ReceivedFromProxy(decoderIr, "START", { data = ircode(VOL_UP) })
  Local.advance(5 * 1000)
  local realGetTime = C4.GetTime
  C4.GetTime = function(self)
    return realGetTime(self) - 60 * 60 * 1000
  end
  Local.advance(1000)
  local held = #irSentTo("DEC", 1)
  Local.advance(30 * 1000)
  C4.GetTime = realGetTime
  T.eq("the hold ends instead of running for another hour", #irSentTo("DEC", 1), held)
end

T.section("IR rejects junk and survives an offline endpoint")
do
  emu.irSends = {}
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode("12 34 zz") })
  ReceivedFromProxy(decoderIr, "PULSE", { data = "<ircode><pattern>" })
  ReceivedFromProxy(decoderIr, "PULSE", { data = "" })
  Local.advance(500)
  T.eq("nothing sent", #emu.irSends, 0)
  local offlineIr = Fixtures.bindingId("Decoder 2 IR")
  ReceivedFromProxy(offlineIr, "PULSE", { data = ircode(POWER) })
  Local.advance(500)
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER) })
  Local.advance(500)
  T.eq("other outputs unaffected", irSentTo("DEC", 1), { POWER })
end

T.section("Serial before the port is configured")
do
  -- Guest mode and SENDGUEST are both refused for a port that is not set GUEST ON.
  local output = logged(function()
    ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR ON\r") })
    Local.advance(500)
  end)
  T.eq("nothing reaches the port", #emu.serialSends, 0)
  T.contains(
    "and the log says why",
    output,
    "RS-232: serial send failed: Enable decoder 001 serial guest mode first by"
  )
end

T.section("Serial to a port the controller cannot open guest mode on")
do
  local decoder = emu.decoders[1]
  decoder.guest.enabled, decoder.guestPortDown = true, true
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR ON\r") })
  Local.advance(200)
  local last = emu.serialSends[#emu.serialSends]
  T.eq("bytes reach the decoder port", { last.kind, last.id, last.data }, { "DEC", 1, "PWR ON\r" })
  local binary = string.char(0x00, 0xFF, 0x0D, 0x7E)
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode(binary) })
  Local.advance(200)
  T.eq("binary safe", emu.serialSends[#emu.serialSends].data, binary)
  T.falsy("not in guest mode", emu.serialSends[#emu.serialSends].guest)
  decoder.guest.enabled, decoder.guestPortDown = false, nil
end

T.section("Serial settings come from the bound driver")
do
  local realDeviceData = C4.GetDeviceData
  function C4:GetDeviceData(deviceId, key)
    if deviceId == 900 and key == "serialsettings" then
      return "9600 8 none 1 none 232"
    end
    return realDeviceData(self, deviceId, key)
  end
  -- Director records the connection, then tells the provider.
  C4:Bind(C4:GetDeviceID(), decoderSerial, 900, 1, "RS_232")
  OnBindingChanged(decoderSerial, "RS_232", true, 900, 1)
  Local.advance(200)
  -- Baud index 5 is 9600.
  T.eq("port configured", emu.decoders[1].guest, { enabled = true, baudIndex = 5, bits = "8n1" })
end

T.section("Serial right after new settings waits for the endpoint to take guest mode")
do
  local before = #emu.serialSends
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("HELD\r") })
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("NEXT\r") })
  Local.advance(400)
  T.eq("nothing goes out while the endpoint restarts its listener", #emu.serialSends, before)
  Local.advance(1600)
  T.eq("then the writes go out in guest mode, in order, behind a line end", {
    emu.serialSends[before + 1],
    emu.serialSends[before + 2],
    emu.serialSends[before + 3],
  }, {
    { kind = "DEC", id = 1, data = "\r", guest = true },
    { kind = "DEC", id = 1, data = "HELD\r", guest = true },
    { kind = "DEC", id = 1, data = "NEXT\r", guest = true },
  })
  Local.advance(2500)
  T.falsy("and the command line is given back", emu.console.guest)
end

--- The SERIAL_DATA the bound driver has been sent, decoded and joined.
local function returned()
  local bytes = {}
  for _, message in ipairs(Local.proxyMessages("SERIAL_DATA")) do
    if message.binding == decoderSerial and message.message == "NOTIFY" then
      bytes[#bytes + 1] = C4:Base64Decode(message.params)
    end
  end
  return table.concat(bytes)
end

--- How many times the controller was asked to enter guest mode.
local function entries()
  local count = 0
  for _, line in ipairs(emu.log) do
    if line:match("^TOV SET %u+ %d+ GUEST%s*$") then
      count = count + 1
    end
  end
  return count
end

T.section("Serial, Two-Way: the reply comes back to the bound driver")
do
  Local.resetRecords()
  emu.decoders[1].device = function(bytes)
    return bytes == "PWR?\r" and "PWR=ON\r" or nil
  end
  local before = entries()
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR?\r") })
  Local.advance(700)
  T.eq("the bytes go out in guest mode", emu.serialSends[#emu.serialSends], {
    kind = "DEC",
    id = 1,
    data = "PWR?\r",
    guest = true,
  })
  T.eq("the device's reply reaches the bound driver", returned(), "PWR=ON\r")
  T.eq("as a notification on its binding", Local.proxyMessages("SERIAL_DATA")[1].binding, decoderSerial)
  Local.advance(1500)
  T.falsy("the command line is given back", emu.console.guest)
  T.eq("after one entry", entries() - before, 1)
  local polled = #emu.log
  emu.decoders[2].online = true
  Local.advance(10 * 1000)
  T.contains("polls go on", table.concat(emu.log, "|", polled + 1), "TOV GET STATUS")
  T.eq("on the one connection", { connections(), #h.net.clients }, { 1, 1 })
  emu.decoders[2].online = false
  Local.advance(20 * 1000)
end

T.section("Serial, Two-Way: a device that takes only the lines it knows")
do
  Local.resetRecords()
  local line, lines = "", {}
  emu.decoders[1].device = function(bytes)
    line = line .. bytes
    local answers = ""
    for one in line:gmatch("([^\r]*)\r") do
      lines[#lines + 1] = one
      answers = answers .. (one == "PWR?" and "PWR=ON\r" or one ~= "" and "ERR\r" or "")
    end
    line = line:match("[^\r]*$")
    return answers
  end
  for _ = 1, 3 do
    ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR?\r") })
    Local.advance(3000)
  end
  T.eq("reads each command on a line of its own", lines, { "", "PWR?", "EXITGUEST", "PWR?", "EXITGUEST", "PWR?" })
  T.eq("and its errors stay out of the replies", returned(), "PWR=ON\rPWR=ON\rPWR=ON\r")
end

T.section("Serial, Two-Way: sends in a row share one stay")
do
  Local.resetRecords()
  emu.decoders[1].device = "echo"
  local before, sends = entries(), #emu.serialSends
  for _, query in ipairs({ "VOL?\r", "INP?\r", "MUTE?\r" }) do
    ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode(query) })
  end
  Local.advance(2000)
  T.eq("one entry", entries() - before, 1)
  T.eq("all three out, in order", {
    emu.serialSends[sends + 2].data,
    emu.serialSends[sends + 3].data,
    emu.serialSends[sends + 4].data,
  }, { "VOL?\r", "INP?\r", "MUTE?\r" })
  T.eq("and every reply back", returned(), "VOL?\rINP?\rMUTE?\r")
  Local.resetRecords()
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("\0\255\r") })
  Local.advance(2000)
  T.eq("binary both ways, 0xFF and NUL included", returned(), "\0\255\r")
end

T.section("Serial, Two-Way: a device asked as often as the system is polled")
do
  emu.decoders[1].device = "echo"
  local function polls(from)
    local count = 0
    for index = from + 1, #emu.log do
      count = count + (emu.log[index] == "TOV GET STATUS" and 1 or 0)
    end
    return count
  end
  local from = #emu.log
  while polls(from) == 0 do
    Local.advance(50)
  end
  -- Each tick of the poll timer from here falls in a turn in guest mode.
  Local.advance(9100)
  from = #emu.log
  for _ = 1, 6 do
    ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR?\r") })
    Local.advance(10 * 1000)
  end
  T.eq("leaves every poll its turn", polls(from), 6)
end

T.section("Serial, Two-Way: a route waits only until the device has answered")
do
  emu.decoders[1].device = "echo"
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR?\r") })
  Local.advance(400)
  T.truthy("in guest mode", emu.console.guest)
  local issued = Local.now()
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  for _ = 1, 300 do
    if emu.decoders[1].routes.video == 2 then
      break
    end
    Local.advance(10)
  end
  T.eq("the route is made", emu.decoders[1].routes.video, 2)
  T.check("before the reply wait is over", Local.now() - issued < 1000, Local.now() - issued .. " ms")
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1000", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  Local.advance(1000)
end

T.section("Serial, Two-Way: a route cuts short the turn of a device that does not answer")
do
  emu.decoders[1].device = nil
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR?\r") })
  Local.advance(400)
  T.truthy("in guest mode", emu.console.guest)
  local issued = Local.now()
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  for _ = 1, 300 do
    if emu.decoders[1].routes.video == 2 then
      break
    end
    Local.advance(10)
  end
  T.eq("the route is made", emu.decoders[1].routes.video, 2)
  T.check("long before the reply wait is over", Local.now() - issued < 1000, Local.now() - issued .. " ms")
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1000", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  Local.advance(1000)
end

T.section("Serial, Two-Way: routes, output, mute and display power go ahead of a serial send asked before them")
do
  emu.decoders[1].device = "echo"
  local DECODER = "Decoder 1 - RX1"
  for _, case in ipairs({
    {
      "a route",
      function()
        ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
      end,
      "TOV SET DEC 001 SWITCH 002 VIDEO",
      function()
        ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1000", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
      end,
    },
    {
      "the decoder's output",
      function()
        ExecuteCommand("Decoder Output", { Decoder = DECODER, State = "Off" })
      end,
      "TOV SET DEC 001 OUTPUT OFF",
      function()
        ExecuteCommand("Decoder Output", { Decoder = DECODER, State = "On" })
      end,
    },
    {
      "its mute",
      function()
        ExecuteCommand("Decoder Mute", { Decoder = DECODER, State = "On" })
      end,
      "TOV SET DEC 001 OUTPUT MUTE ON",
      function()
        ExecuteCommand("Decoder Mute", { Decoder = DECODER, State = "Off" })
      end,
    },
    {
      "display power",
      function()
        ExecuteCommand("Display Power", { Decoder = DECODER, State = "Off" })
      end,
      "TOV SET DEC 001 CEC SEND 40 36",
      function() end,
    },
  }) do
    ExecuteCommand("Send IR", { Endpoint = DECODER, ["Pronto Code"] = LONG })
    Local.advance(500)
    local from = #emu.log
    ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR?\r") })
    case[2]()
    Local.advance(5000)
    local order = {}
    for index = from + 1, #emu.log do
      local line = emu.log[index]
      if line == case[3] or line:match("^TOV SET %u+ %d+ GUEST%s*$") then
        order[#order + 1] = line
      end
    end
    T.eq(case[1] .. ": once the IR code is answered, it goes first", order, { case[3], "TOV SET DEC 001 GUEST" })
    case[4]()
    Local.advance(1000)
  end
end

T.section("Serial, Two-Way: a device driver that sends again as soon as it has its reply")
do
  -- One command at a time: the next 100 ms after the reply, or 2 s after the
  -- send when none comes.
  local QUERY, REPLY = "ka 01 ff\r", "a 01 OK01x"
  emu.decoders[1].device = function(bytes)
    return bytes == QUERY and REPLY or nil
  end
  Local.resetRecords()
  local from, before = #emu.log, entries()
  local sends, replies, latencies = 0, 0, {}
  --- @type number|nil
  local sentAt = nil
  --- @type number|nil
  local nextAt = Local.now()
  local stop = Local.now() + 30 * 1000
  while Local.now() < stop do
    if nextAt and Local.now() >= nextAt then
      ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode(QUERY) })
      sends, sentAt, nextAt = sends + 1, Local.now(), nil
    end
    Local.advance(10)
    local got = select(2, returned():gsub("x", ""))
    if sentAt and got > replies then
      replies = got
      latencies[#latencies + 1] = Local.now() - sentAt
      sentAt, nextAt = nil, Local.now() + 100
    elseif sentAt and Local.now() - sentAt >= 2000 then
      sentAt, nextAt = nil, Local.now() + 100
    end
  end
  Local.advance(3000)
  table.sort(latencies)
  local polls = 0
  for index = from + 1, #emu.log do
    polls = polls + (emu.log[index] == "TOV GET STATUS" and 1 or 0)
  end
  T.eq("every send is answered", replies, sends)
  T.check("many sends", sends > 50, sends)
  T.check("each reply within the driver's 2 s", latencies[#latencies] < 2000, latencies[#latencies] .. " ms")
  local ninth = latencies[math.ceil(#latencies * 0.9)]
  T.check("nine in ten at once", ninth < 300, ninth .. " ms")
  T.check("the polls go on, every 10 s", polls >= 3, polls)
  T.check("and the sends share a stay between them", entries() - before <= 10, entries() - before)
end

T.section("Serial, Two-Way: a send behind an IR send waits only for the IR answer")
do
  -- IR SEND's answer comes when the code has gone out, not when the line has
  -- carried it, so it is no measure of how long guest entry takes to settle.
  emu.decoders[1].device = "echo"
  local usual = emu.longIrDelayMs
  emu.longIrDelayMs = 3500
  for _, case in ipairs({
    {
      "a bound IR driver's code",
      function()
        ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(LONG) })
      end,
    },
    {
      "a Send IR command's code",
      function()
        ExecuteCommand("Send IR", { Endpoint = "Decoder 1 - RX1", ["Pronto Code"] = LONG })
      end,
    },
  }) do
    case[2]()
    Local.advance(1000)
    local sends, asked = #emu.serialSends, Local.now()
    ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR?\r") })
    for _ = 1, 1000 do
      if #emu.serialSends > sends then
        break
      end
      Local.advance(10)
    end
    T.eq(
      case[1] .. ": the bytes go out in guest mode",
      emu.serialSends[sends + 1] and emu.serialSends[sends + 1].guest,
      true
    )
    -- The IR answer comes 2.5 s after the send is asked for.
    T.check(case[1] .. ": within a second of the IR answer", Local.now() - asked < 3500, Local.now() - asked .. " ms")
    Local.advance(3000)
  end
  emu.longIrDelayMs = usual
end

T.section("Serial, Two-Way: what guest mode cannot carry goes out as SENDGUEST HEX")
do
  emu.decoders[1].device = nil
  emu.decoders[1].guestPortDown = true
  local sends, before = #emu.serialSends, entries()
  local output = logged(function()
    ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR ON\r") })
    ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR OFF\r") })
    Local.advance(2000)
  end)
  T.eq("a refused entry falls back", { emu.serialSends[sends + 1].data, emu.serialSends[sends + 1].guest }, {
    "PWR ON\r",
    nil,
  })
  T.eq("for each send", emu.serialSends[sends + 2].data, "PWR OFF\r")
  T.contains("in the controller's words", output, "Connect to decoder 001 guest port 6752 failed.")
  local _, warnings = output:gsub("not sent in guest mode", "")
  T.eq("said once", warnings, 1)
  T.eq("after two tries", entries() - before, 2)
  emu.decoders[1].guestPortDown = false

  sends, before = #emu.serialSends, entries()
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("say exitguest\r") })
  Local.advance(2000)
  T.eq("bytes that hold EXITGUEST are not sent in guest mode", entries() - before, 0)
  T.eq("but with SENDGUEST HEX", { emu.serialSends[sends + 1].data, emu.serialSends[sends + 1].guest }, {
    "say exitguest\r",
    nil,
  })
end

T.section("Serial, Two-Way: a stop in guest mode gives the command line back")
do
  emu.decoders[1].device = "echo"
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR?\r") })
  Local.advance(400)
  T.truthy("in guest mode", emu.console.guest)
  ExecuteCommand("LUA_ACTION", { ACTION = "Reconnect" })
  Local.advance(100)
  T.falsy("the reconnect left it first", emu.console.guest)
  Local.advance(5000)
  T.contains("and connected again", Properties["Driver Status"], "Connected")

  -- 50 ms after the entry, while the driver still waits for its quiet: the
  -- controller has entered guest mode already.
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR?\r") })
  Local.advance(50)
  T.truthy("an entry in flight", emu.console.guest)
  local opened = Local.now()
  ExecuteCommand("LUA_ACTION", { ACTION = "Reconnect" })
  Local.advance(100)
  T.falsy("a reconnect leaves it too", emu.console.guest)
  for _ = 1, 100 do
    if Properties["Driver Status"]:find("^Connected") then
      break
    end
    Local.advance(100)
  end
  T.check("and is connected again in seconds", Local.now() - opened < 5000, Local.now() - opened .. " ms")

  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR?\r") })
  Local.advance(50)
  Properties["IP Address"] = ""
  OnPropertyChanged("IP Address")
  Local.advance(100)
  T.falsy("so does a stop", emu.console.guest)
  Properties["IP Address"] = "192.168.6.100"
  OnPropertyChanged("IP Address")
  Local.advance(5000)
  T.contains("connected again", Properties["Driver Status"], "Connected")
end

T.section("Serial Reply Wait shows only with Two-Way")
do
  Properties["Serial Pass-Through"] = "Send Only"
  OnPropertyChanged("Serial Pass-Through")
  T.eq("hidden for Send Only", Local.attribs["Serial Reply Wait (Milliseconds)"], 1)
  Properties["Serial Pass-Through"] = "Two-Way"
  OnPropertyChanged("Serial Pass-Through")
  T.eq("shown for Two-Way", Local.attribs["Serial Reply Wait (Milliseconds)"], 0)
  emu.decoders[1].device = nil
end

T.section("Serial, Send Only, stays on the one connection, in command mode")
do
  Properties["Serial Pass-Through"] = "Send Only"
  OnPropertyChanged("Serial Pass-Through")
  emu.log = {}
  Local.resetRecords()
  local opened = #h.net.clients
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("VOL?\r") })
  ExecuteCommand("Send Serial", { Endpoint = "Decoder 1 - RX1", Format = "Text", Data = "PWR\\r" })
  Local.advance(1000)
  T.eq("one connection, and no other opened", { connections(), #h.net.clients }, { 1, opened })
  T.falsy("the controller was not put in guest mode", emu.console.guest)
  local guestCommands = 0
  for _, line in ipairs(emu.log) do
    if line:match("^TOV SET %u+ %d+ GUEST%s*$") then
      guestCommands = guestCommands + 1
    end
  end
  T.eq("and was never asked to enter it", guestCommands, 0)
  T.eq("nothing was sent back to the bound driver", #Local.proxyMessages("SERIAL_DATA"), 0)

  emu.serialSends = {}
  local long = string.rep("0123456789", 20)
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode(long) })
  Local.advance(2000)
  local sent = {}
  for i, send in ipairs(emu.serialSends) do
    sent[i] = send.data
  end
  T.eq("a write longer than one command holds arrives whole", table.concat(sent), long)
end

T.section("Another client on the controller")
do
  -- The controller has one command line. A second Telnet client that puts it in
  -- guest mode takes it away from everyone, and closing that client does not
  -- give it back. The driver's connection has had its commands answered, so it
  -- is not sent EXITGUEST, which costs a connection at a normal prompt: the
  -- driver gives it up and takes the command line back from the next one.
  Local.resetRecords()
  local opened = #h.net.clients
  local first = h.net.current()
  local firstWritten = #first.written
  local other = h.net.connect()
  Local.advance(100)
  other:Write("TOV SET DEC 001 GUEST\r")
  other:Close()
  T.truthy("the command line is in guest mode", emu.console.guest)
  local log = #emu.log
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1000", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  Local.advance(150 * 1000)
  T.falsy("the driver took it back", emu.console.guest)
  local disconnects, asked = 0, 0
  for _, event in ipairs(Local.events) do
    if event == "Controller Disconnected" then
      disconnects = disconnects + 1
    end
  end
  for i = firstWritten + 1, #first.written do
    if first.written[i]:find("EXITGUEST", 1, true) then
      asked = asked + 1
    end
  end
  T.eq("by reconnecting once", { connections(), disconnects, first.open }, { 1, 1, false })
  T.eq("the connection it gave up was not sent EXITGUEST", asked, 0)
  T.eq("the next was, behind one CR", { h.net.current().written[1], h.net.current().written[2] }, {
    "\r",
    "EXITGUEST",
  })
  T.contains("and polls again", table.concat(emu.log, "|", log + 1), "TOV GET STATUS")
  log = #emu.log
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  Local.advance(1000)
  T.contains("commands are executed again", table.concat(emu.log, "|", log + 1), "TOV SET DEC 001 SWITCH 002 VIDEO")
  T.eq("for real", emu.decoders[1].routes.video, 2)
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("MUTE\r") })
  Local.advance(200)
  local last = emu.serialSends[#emu.serialSends]
  T.eq("serial included", { last.data, last.guest }, { "MUTE\r", nil })
  T.eq("and the driver opened one connection to do it", #h.net.clients, opened + 2)
  Local.resetRecords()
end

T.section("RS-232 Follows Video skips a decoder whose port is set up for pass-through")
do
  -- A real controller refuses an RS-232 route to a decoder whose port is set
  -- GUEST ON, which is how the bound driver's settings reach the port.
  Properties["RS-232 Follows Video"] = "Yes"
  local serialFrom = emu.decoders[1].routes.serial
  local from = #emu.log
  local output = logged(function()
    ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1002", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
    Local.advance(1000)
    ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
    Local.advance(1000)
    ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1002", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
    Local.advance(1000)
  end)
  T.excludes("no RS-232 route is asked for", table.concat(emu.log, "|", from + 1), "RS232")
  T.excludes("so none is refused", output, "can not change source in guest mode")
  local _, said = output:gsub("set up for serial pass%-through, so RS%-232 does not follow video", "")
  T.eq("the log says why, once", said, 1)
  T.eq("the RS-232 route stays where it was", emu.decoders[1].routes.serial, serialFrom)
  T.eq("video and audio are switched all the same", { emu.decoders[1].routes.video, emu.decoders[1].routes.audio }, {
    3,
    3,
  })
  T.eq("and reported", Local.source(1), "3")

  -- With the serial driver unbound, another client sets the port back. The
  -- driver reads that in the detail it fetches on connect.
  C4:Unbind(900, 1)
  OnBindingChanged(decoderSerial, "RS_232", false, 900, 1)
  emu.decoders[1].guest.enabled = false
  ExecuteCommand("LUA_ACTION", { ACTION = "Reconnect" })
  Local.advance(5000)
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1001", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  Local.advance(1000)
  T.eq("a port the controller reports off follows video again", emu.decoders[1].routes.serial, 2)
  C4:Bind(C4:GetDeviceID(), decoderSerial, 900, 1, "RS_232")
  OnBindingChanged(decoderSerial, "RS_232", true, 900, 1)
  Local.advance(1000)
  T.eq("binding it again sets the port up again", emu.decoders[1].guest.enabled, true)
  -- Before any detail read: what the driver set itself is what it goes by.
  local since = #emu.log
  ReceivedFromProxy(5001, "SET_INPUT", { INPUT = "1002", OUTPUT = "2000", VIDEO = "True", AUDIO = "False" })
  Local.advance(1000)
  T.excludes("and the next selection skips RS-232 at once", table.concat(emu.log, "|", since + 1), "RS232")
  Properties["RS-232 Follows Video"] = "No"
  T.eq("on one connection", connections(), 1)
  Local.resetRecords()
end

T.section("Firmware that does not know SENDGUEST")
do
  -- A real controller on firmware older than 1.10.03.
  emu.sendGuest = "reject"
  local sends = #emu.serialSends
  local output = logged(function()
    ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR ON\r") })
    ExecuteCommand("Send Serial", { Endpoint = "Decoder 1 - RX1", Format = "Text", Data = "PWR\\r" })
    Local.advance(1000)
    ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("VOL UP\r") })
    ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("VOL UP\r") })
    Local.advance(1000)
  end)
  emu.sendGuest = "accept"
  local _, warnings = output:gsub("RS%-232: serial send failed: ", "")
  T.eq("sends that keep failing, a programming send among them, are warned of once", warnings, 1)
  T.contains(
    "a bound driver's send fails in the controller's words",
    output,
    'RS-232: serial send failed: DEC unknow param. Type "HELP" for more reference.'
  )
  T.contains(
    "the programming send was tried with the rest",
    table.concat(emu.log, "|"),
    "TOV SET DEC 001 SENDGUEST HEX 50 57 52 0D"
  )
  T.eq("nothing goes out of the port", #emu.serialSends, sends)
  T.eq("on a connection that stays up", { connections(), Local.fired("Controller Disconnected") }, { 1, false })
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR ON\r") })
  Local.advance(200)
  T.eq("a send the controller accepts still goes out", emu.serialSends[#emu.serialSends].data, "PWR ON\r")
  emu.sendGuest = "reject"
  local after = logged(function()
    ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR ON\r") })
    Local.advance(1000)
  end)
  emu.sendGuest = "accept"
  T.contains("and after it, a failure is warned of again", after, "RS-232: serial send failed: DEC unknow param.")
end

T.section("The controller's firmware decides where only one serial pass-through works")
do
  local function onFirmware(firmware, sendGuest)
    emu.firmware, emu.sendGuest = firmware, sendGuest
    ExecuteCommand("LUA_ACTION", { ACTION = "Refresh_Status" })
    Local.advance(2000)
  end
  local function guestEntries(from)
    local count = 0
    for index = from + 1, #emu.log do
      if emu.log[index]:match("^TOV SET %u+ %d+ GUEST%s*$") then
        count = count + 1
      end
    end
    return count
  end
  emu.decoders[1].device = function(bytes)
    return bytes == "PWR?\r" and "PWR=ON\r" or nil
  end
  Properties["Serial Pass-Through"] = "Send Only"
  OnPropertyChanged("Serial Pass-Through")

  onFirmware("1.10.01(L)", "reject")
  T.eq("on 1.10.01, which has no SENDGUEST, Serial Pass-Through is hidden", Local.attribs["Serial Pass-Through"], 1)
  T.eq("and the reply wait shown", Local.attribs["Serial Reply Wait (Milliseconds)"], 0)
  local sends = #emu.serialSends
  Local.resetRecords()
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR?\r") })
  ExecuteCommand("Send Serial", { Endpoint = "Decoder 1 - RX1", Format = "Text", Data = "VOL?\\r" })
  Local.advance(3000)
  T.eq("a bound driver's send and a programming send go out in guest mode, though the property says Send Only", {
    emu.serialSends[sends + 2],
    emu.serialSends[sends + 3],
  }, {
    { kind = "DEC", id = 1, data = "PWR?\r", guest = true },
    { kind = "DEC", id = 1, data = "VOL?\r", guest = true },
  })
  T.eq("and the device's reply comes back", returned(), "PWR=ON\r")
  T.falsy("the command line is given back", emu.console.guest)

  Properties["Serial Pass-Through"] = "Two-Way"
  OnPropertyChanged("Serial Pass-Through")
  onFirmware("1.10.03(L)", "accept")
  T.eq("on 1.10.03, where both work, it is shown again", Local.attribs["Serial Pass-Through"], 0)
  T.eq("with the reply wait, as it says Two-Way", Local.attribs["Serial Reply Wait (Milliseconds)"], 0)
  Local.resetRecords()
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR?\r") })
  Local.advance(3000)
  T.eq("a device's reply comes back", returned(), "PWR=ON\r")

  Properties["Serial Pass-Through"] = "Send Only"
  OnPropertyChanged("Serial Pass-Through")
  T.eq("Send Only hides the reply wait", Local.attribs["Serial Reply Wait (Milliseconds)"], 1)
  local from = #emu.log
  sends = #emu.serialSends
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR?\r") })
  ExecuteCommand("Send Serial", { Endpoint = "Decoder 1 - RX1", Format = "Text", Data = "VOL?\\r" })
  Local.advance(3000)
  T.eq("and sends go out with SENDGUEST HEX", {
    emu.serialSends[sends + 1],
    emu.serialSends[sends + 2],
  }, {
    { kind = "DEC", id = 1, data = "PWR?\r" },
    { kind = "DEC", id = 1, data = "VOL?\r" },
  })
  T.eq("and guest mode is never entered", guestEntries(from), 0)

  onFirmware("1.11.00(L)", "accept")
  T.eq("on firmware the driver has not been tried on, the property decides too", {
    Local.attribs["Serial Pass-Through"],
    Local.attribs["Serial Reply Wait (Milliseconds)"],
  }, { 0, 1 })
  Properties["Serial Pass-Through"] = "Two-Way"
  OnPropertyChanged("Serial Pass-Through")
  emu.decoders[1].device = nil
end

T.section("Serial settings refused while the endpoint was offline go out once it is back")
do
  --- The serial settings sent since a point in the log, and the writes after each.
  local function portLines(from)
    local lines = {}
    for index = from + 1, #emu.log do
      local said = emu.log[index]:match("^TOV SET DEC 001 (GUEST ON BR.*)$")
      if said then
        lines[#lines + 1] = said
      end
    end
    return lines
  end
  local NINE_SIX = "GUEST ON BR 5 BIT 8n1"
  --- Drops the connection, and waits for the next to find every endpoint offline.
  local function reconnect(ms)
    emu.decoders[1].guest = { enabled = false, baudIndex = 9, bits = "8n1" }
    emu:networkReturned(math.huge)
    h.net.current():drop()
    Local.advance(4000)
    emu:networkReturned(ms)
  end

  Local.resetRecords()
  local from = #emu.log
  reconnect(5000)
  T.eq("the connect's are refused", { portLines(from), emu.decoders[1].guest.enabled }, { { NINE_SIX }, false })
  Local.advance(30 * 1000)
  T.eq("sent again once the endpoint is back, and once only", portLines(from), { NINE_SIX, NINE_SIX })
  T.eq("so the port has them", emu.decoders[1].guest, { enabled = true, baudIndex = 5, bits = "8n1" })
  T.falsy("with no outage reported", Local.fired("Endpoint Offline"))

  from = #emu.log
  emu:setOnline("DEC", 1, false)
  Local.advance(30 * 1000)
  emu:setOnline("DEC", 1, true)
  Local.advance(30 * 1000)
  T.truthy("an outage later", Local.fired("Endpoint Online"))
  T.eq("needs none, as the port still has them", portLines(from), {})

  reconnect(0)
  local sends = #emu.serialSends
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("FIRST\r") })
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("SECOND\r") })
  Local.advance(1000)
  T.eq("a write before the next poll sends them first", emu.decoders[1].guest.enabled, true)
  T.eq("and waits", #emu.serialSends, sends)
  Local.advance(3000)
  T.eq("then both writes go out, in order", {
    emu.serialSends[sends + 2],
    emu.serialSends[sends + 3],
  }, {
    { kind = "DEC", id = 1, data = "FIRST\r", guest = true },
    { kind = "DEC", id = 1, data = "SECOND\r", guest = true },
  })
  Local.advance(30 * 1000)

  -- Bound while the decoder is offline, and unbound before it is back.
  emu:setOnline("DEC", 1, false)
  emu.decoders[1].guest = { enabled = false, baudIndex = 9, bits = "8n1" }
  from = #emu.log
  OnBindingChanged(decoderSerial, "RS_232", true, 900, 1)
  Local.advance(1000)
  T.eq("a new binding's are refused too", { #portLines(from), emu.decoders[1].guest.enabled }, { 1, false })
  C4:Unbind(900, 1)
  OnBindingChanged(decoderSerial, "RS_232", false, 900, 1)
  emu:setOnline("DEC", 1, true)
  Local.advance(30 * 1000)
  T.eq("and not sent again for a device that is gone", #portLines(from), 1)
  C4:Bind(C4:GetDeviceID(), decoderSerial, 900, 1, "RS_232")
  OnBindingChanged(decoderSerial, "RS_232", true, 900, 1)
  Local.advance(3000)
end

T.section("Unbinding")
do
  C4:Unbind(900, 1)
  OnBindingChanged(decoderSerial, "RS_232", false, 900, 1)
  Local.advance(500)
  ExecuteCommand("Send Serial", { Endpoint = "Decoder 1 - RX1", Format = "Text", Data = "PWR\\r" })
  Local.advance(1000)
  T.eq("a programming send still goes out", emu.serialSends[#emu.serialSends].data, "PWR\r")

  local sends, before = #emu.serialSends, entries()
  emu.encoders[1].guest.enabled, emu.encoders[1].guestPortDown = true, true
  ExecuteCommand("Send Serial", { Endpoint = "Encoder 1 - TX1", Format = "Text", Data = "say exitguest\\r" })
  ExecuteCommand("Send Serial", { Endpoint = "Encoder 1 - TX1", Format = "Text", Data = "PWR ON\\r" })
  Local.advance(2000)
  T.eq("to a port no driver was ever bound to, what guest mode refuses goes out with SENDGUEST HEX", {
    emu.serialSends[sends + 1],
    emu.serialSends[sends + 2],
  }, {
    { kind = "ENC", id = 1, data = "say exitguest\r" },
    { kind = "ENC", id = 1, data = "PWR ON\r" },
  })
  T.eq("after one refused entry", entries() - before, 1)
end

T.section("Programming sends")
do
  emu.irSends, emu.serialSends, emu.cecSends = {}, {}, {}
  ExecuteCommand("Send IR", { Endpoint = "Decoder 1 - RX1", ["Pronto Code"] = POWER })
  ExecuteCommand("Send Serial", { Endpoint = "Encoder 1 - TX1", Format = "Text", Data = "PWR\\r" })
  ExecuteCommand("Send Serial", { Endpoint = "Encoder 1 - TX1", Format = "Hex", Data = "02 41 03" })
  ExecuteCommand("Display Power", { Decoder = "Decoder 1 - RX1", State = "Off" })
  ExecuteCommand("Send CEC", { Endpoint = "Decoder 1 - RX1", ["Hex Bytes"] = "4f82 1000" })
  Local.advance(1000)
  T.eq("ir", irSentTo("DEC", 1), { POWER })
  T.eq("serial text with escapes", emu.serialSends[1].data, "PWR\r")
  T.eq("serial hex", emu.serialSends[2].data, "\2A\3")
  T.eq("cec standby", emu.cecSends[1].bytes, "40 36")
  T.eq("cec raw", emu.cecSends[2].bytes, "4F 82 10 00")
end

T.section("Send Serial with hex that is not hex")
do
  emu.serialSends = {}
  local from = #emu.log
  local output = logged(function()
    ExecuteCommand("Send Serial", { Endpoint = "Encoder 1 - TX1", Format = "Hex", Data = "4G" })
    ExecuteCommand("Send Serial", { Endpoint = "Encoder 1 - TX1", Format = "Hex", Data = "123" })
    ExecuteCommand("Send Serial", { Endpoint = "Encoder 1 - TX1", Format = "Hex", Data = "" })
    Local.advance(1000)
  end)
  T.eq("the characters typed are not sent as bytes", emu.serialSends, {})
  T.excludes("nothing is sent at all", table.concat(emu.log, "|", from + 1), "SENDGUEST")
  T.contains("and the log says why", output, "Send Serial: '4G' is not hex")
  ExecuteCommand("Send Serial", { Endpoint = "Encoder 1 - TX1", Format = "Text", Data = "4G" })
  Local.advance(1000)
  T.eq("the same characters as text are", emu.serialSends[1].data, "4G")
end

T.section("Send CEC and Send IR with a code that is none")
do
  local TV = "Decoder 1 - RX1"
  for _, case in ipairs({
    { "Send CEC", { Endpoint = TV, ["Hex Bytes"] = "4G" }, "Send CEC: '4G' is not hex" },
    { "Send CEC", { Endpoint = TV, ["Hex Bytes"] = "40 3" }, "Send CEC: '40 3' is not hex" },
    { "Send CEC", { Endpoint = TV, ["Hex Bytes"] = "" }, "Send CEC: '' is not hex" },
    { "Send CEC", { Endpoint = TV }, "Send CEC: 'nil' is not hex" },
    { "Send CEC", { Endpoint = "TV", ["Hex Bytes"] = "40 36" }, "Unrecognized endpoint 'TV'" },
    {
      "Send IR",
      { Endpoint = TV, ["Pronto Code"] = POWER .. " 00G0" },
      "Send IR: '00G0' is not a 4-digit hex word",
    },
    { "Send IR", { Endpoint = TV, ["Pronto Code"] = "0000 006D 0000" }, "Send IR: IR code is too short" },
    { "Send IR", { Endpoint = TV, ["Pronto Code"] = "" }, "Send IR: IR code is too short" },
    { "Send IR", { Endpoint = TV }, "Send IR: missing IR code" },
    { "Send IR", { Endpoint = "TV", ["Pronto Code"] = POWER }, "Unrecognized endpoint 'TV'" },
  }) do
    local from = #emu.log
    local output = logged(function()
      ExecuteCommand(case[1], case[2])
      Local.advance(1000)
    end)
    T.contains(case[3], output, case[3])
    T.excludes("and nothing is sent", table.concat(emu.log, "|", from + 1), " SEND")
  end
end

T.finish()
