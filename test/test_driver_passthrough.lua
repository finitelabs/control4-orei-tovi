-- Pins IR and RS-232 pass-through, the bindings ordinary Control4 device drivers
-- (TVs, Apple TV, receivers) attach to:
--   * IR arrives as PULSE / START / STOP with an <ircode> or <codes> macro whose
--     Pronto pattern goes out unconverted as "IR SEND", honoring repeat count,
--     delays, macro order, toggle codes, and a held button until its release;
--   * serial arrives as SEND with base64 data and goes out as SENDGUEST HEX; the
--     bound driver's <serialsettings> configure the port; in Two-Way mode a
--     dedicated guest session carries bytes both ways, base64 SERIAL_DATA back.
--
-- Run from the driver root: make test (or ./test/run_test.sh test_driver_passthrough.lua)

local T = require("testlib")
local Fixtures = require("tovi_fixtures")
local Local = Fixtures.Local

local h = Fixtures.boot({
  emulator = { encoders = { [1] = {} }, decoders = { [1] = { source = 1 }, [2] = { online = false } } },
})
local emu = h.emu

local POWER = "0000 006D 0000 0022 0157 00AC 0015 0016 0015 05EF"
local VOL_UP = "0000 006D 0000 0022 0157 00AC 0015 0040 0015 05EF"
local TOGGLE_A = "0000 0073 0000 000B 0040 0020 0020 0020 0020 0CA6"
local TOGGLE_B = "0000 0073 0000 000B 0040 0020 0020 0040 0020 0CA6"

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
  emu.irSends = {}
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER, { repeatcount = "3" }) })
  Local.advance(500)
  T.eq("sent three times", #irSentTo("DEC", 1), 3)
  emu.irSends = {}
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER, { repeatcount = "0" }) })
  Local.advance(500)
  T.eq("repeat 0 still sends once", #irSentTo("DEC", 1), 1)
  emu.irSends = {}
  Properties["Honor IR Repeat Count"] = "No"
  ReceivedFromProxy(decoderIr, "PULSE", { data = ircode(POWER, { repeatcount = "3" }) })
  Local.advance(500)
  T.eq("repeat ignored when told to", #irSentTo("DEC", 1), 1)
  Properties["Honor IR Repeat Count"] = "Yes"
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

T.section("Serial send-only")
do
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("PWR ON\r") })
  Local.advance(200)
  local last = emu.serialSends[#emu.serialSends]
  T.eq("bytes reach the decoder port", { last.kind, last.id, last.data }, { "DEC", 1, "PWR ON\r" })
  local binary = string.char(0x00, 0xFF, 0x0D, 0x7E)
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode(binary) })
  Local.advance(200)
  T.eq("binary safe", emu.serialSends[#emu.serialSends].data, binary)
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
  T.eq("port configured", emu.guestConfig["DEC:1"], { baud = 9600, bits = "8n1" })
end

T.section("Two-way serial")
do
  Local.resetRecords()
  Properties["Serial Pass-Through"] = "Two-Way"
  OnPropertyChanged("Serial Pass-Through")
  -- Connect, prompt, settle, enter guest, quiet second.
  Local.advance(3000)
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("VOL?\r") })
  Local.advance(100)
  local last = emu.serialSends[#emu.serialSends]
  T.eq("sent through the guest session", { last.data, last.guest }, { "VOL?\r", true })
  h.net.deliverSerial("DEC", 1, "VOL 22\r")
  Local.advance(100)
  local replies = Local.proxyMessages("SERIAL_DATA")
  T.eq("reply delivered to the bound driver", #replies, 1)
  T.eq("as base64 on the RS-232 binding", { replies[1].binding, C4:Base64Decode(replies[1].params) }, {
    decoderSerial,
    "VOL 22\r",
  })
  T.eq("as a notify", replies[1].message, "NOTIFY")

  Properties["Serial Pass-Through"] = "Send Only"
  OnPropertyChanged("Serial Pass-Through")
  Local.advance(200)
  ReceivedFromProxy(decoderSerial, "SEND", { data = C4:Base64Encode("MUTE\r") })
  Local.advance(200)
  last = emu.serialSends[#emu.serialSends]
  T.eq("back to SENDGUEST", { last.data, last.guest }, { "MUTE\r", nil })
end

T.section("Unbinding stops the port")
do
  C4:Unbind(900, 1)
  OnBindingChanged(decoderSerial, "RS_232", false, 900, 1)
  Properties["Serial Pass-Through"] = "Two-Way"
  OnPropertyChanged("Serial Pass-Through")
  Local.advance(3000)
  local guests = 0
  for _, client in ipairs(h.net.clients) do
    if client.open and client.conn.guest then
      guests = guests + 1
    end
  end
  T.eq("no guest session for an unbound port", guests, 0)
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

T.finish()
