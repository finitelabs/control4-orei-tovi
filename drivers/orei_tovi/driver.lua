-- OREI ToVi AV-over-IP matrix driver (X4UH-CB controller).
--
-- One driver for the whole system. It talks to the controller's TOV command line
-- over Telnet or the controller's rear RS-232 port (src/tovi/controller.lua) and:
--   * routes video and audio for the AV switch proxy. Static connections encode
--     the OREI endpoint id: encoder N is connection 999 + N, decoder N is 1999 + N.
--     Control4 cannot add AV connections at runtime, so the driver ships in fixed
--     sizes (variants.json), each declaring its own count of them;
--   * polls TOV GET STATUS for routes and endpoint health, and exposes health to
--     programming as one fixed set of variables, events (including "offline for
--     N minutes", for power-cycling a PoE port), and conditionals, the same for
--     any number of endpoints: an endpoint event names its endpoint through the
--     conditionals;
--   * gives every discovered encoder and decoder an IR_OUT and an RS_232 provider
--     binding, so ordinary Control4 IR and serial device drivers (TVs, Apple TV,
--     receivers) bind straight to the endpoint the device is wired to.
-- The controller reports no change of its own, so state comes from polling; the API
-- reference this is built against is FW 1.10.03.

--#ifndef DRIVERCENTRAL
DRIVER_GITHUB_REPO = "finitelabs/control4-orei-tovi"
--#endif

require("lib.utils")
require("drivers-common-public.global.handlers")
require("drivers-common-public.global.lib")
require("drivers-common-public.global.timer")

JSON = require("JSON")

local constants = require("constants")
local log = require("lib.logging")
local persist = require("lib.persist")
local values = require("lib.values")
local conditionals = require("lib.conditionals")
local bindings = require("lib.bindings")
local Controller = require("tovi.controller")
local IrEmitter = require("tovi.ir")
local Protocol = require("tovi.protocol")
local SerialPort = require("tovi.serial")
local Session = require("tovi.session")
local System = require("tovi.system")
local updateSettings = require("lib.update-settings")
--#ifdef DRIVERCENTRAL
local drivercentral = require("lib.drivercentral")
local supportCode = require("lib.support-code")
local diagnostics = require("lib.diagnostics")
--#endif
--#ifndef DRIVERCENTRAL
local driverFilenames = require("lib.driver-filenames")
local githubUpdater = require("lib.github-updater")
--#endif

gInitialized = false

local ENC = Protocol.Kind.ENCODER
local DEC = Protocol.Kind.DECODER
local URGENT = Session.Priority.URGENT
local HIGH = Session.Priority.HIGH
local NORMAL = Session.Priority.NORMAL
local LOW = Session.Priority.LOW

--- Status blocks grow with the endpoint count; give them room.
local STATUS_TIMEOUT_MS = 15 * ONE_SECOND

--- Shortest status poll interval, matching the property's minimum in driver.xml.
local MIN_POLL_INTERVAL_S = 5

--- How often offline durations and offline alerts are re-evaluated.
local HEALTH_CHECK_INTERVAL_MS = 30 * ONE_SECOND

--- A room-off DISCONNECT_OUTPUT waits this long, so a source change that briefly
--- disconnects and reconnects the output does not blank the screen.
local ROOM_OFF_DELAY_MS = 1.5 * ONE_SECOND

--- A DISCONNECT_OUTPUT this soon after a selection on the same output is the
--- proxy's known spurious disconnect (Watch to Listen, before OS 3.4) and is ignored.
local SELECTION_GUARD_MS = 1.5 * ONE_SECOND

--- After the driver reboots an endpoint, its outage is expected: offline and
--- alert events for it are held back for this long.
local REBOOT_GRACE_S = 3 * 60

--- CEC frames for display power, sent from the decoder (logical address 4,
--- Playback Device 1) to the TV (0): Image View On, and Standby.
local CEC_DISPLAY_ON = "40 04"
local CEC_DISPLAY_OFF = "40 36"

--- Endpoints are registered one per tick, this far apart, so a large discovery
--- never holds IR, serial, or room selections for long.
local REGISTRATION_TICK_MS = 20

--- Events carry no data: programming learns which endpoint an event is about
--- from the conditionals, when it runs. Endpoint events therefore fire one at a
--- time, this far apart, so the programming for one can run before the next
--- changes the event endpoint.
local ANNOUNCE_GAP_MS = 250

--- The first of a run of events waits this long, so the poll that queued it has
--- finished, and updated Offline Endpoints, before programming runs.
local ANNOUNCE_START_MS = 20

--- The conditionals' endpoint lists are rebuilt this long after the last
--- endpoint was discovered or renamed, so a whole discovery rebuilds them once.
local CONDITIONAL_LIST_DELAY_MS = 2 * ONE_SECOND

--- On a large system the names arrive one detail reply at a time for a minute or
--- more, which would hold the lists back as long; they are rebuilt at least this
--- often while that lasts.
local CONDITIONAL_LIST_MAX_DELAY_MS = 10 * ONE_SECOND

--- Programming "Signal" choices -> SWITCH keywords.
local SIGNAL_CHOICES = {
  ["Video and Audio"] = { Protocol.Signal.VIDEO, Protocol.Signal.AUDIO },
  ["Video"] = { Protocol.Signal.VIDEO },
  ["Audio"] = { Protocol.Signal.AUDIO },
  ["All Signals"] = { Protocol.Signal.ALL },
  ["USB"] = { Protocol.Signal.USB },
  ["IR"] = { Protocol.Signal.IR },
  ["RS-232"] = { Protocol.Signal.RS232 },
  ["CEC"] = { Protocol.Signal.CEC },
}

--- @type Controller
local controller
--- @type System
local system
--- binding id -> IR emitter for that binding.
--- @type table<integer, IrEmitter>
local irEmitters = {}
--- binding id -> serial port for that binding.
--- @type table<integer, SerialPort>
local serialPorts = {}
--- Whether a status poll is waiting for its reply.
local pollInFlight = false
--- Whether the poll timer has asked for a status since the last one was answered.
local pollDue = false
--- Whether the controller was connected at the last state change (edge detection).
local wasConnected = false
--#ifdef DRIVERCENTRAL
--- Set while a restored license restarts the connection the license gate stopped. The gate left wasConnected as it
--- was, so the restart's CONNECTING is no edge; what it ends in is.
local resuming = false
--#endif
--- "output:leg" -> input connection last reported to the proxy.
--- @type table<string, integer>
local reportedRoutes = {}
--- decoder id -> true while a selection on it is recent (see SELECTION_GUARD_MS).
--- @type table<integer, boolean>
local recentSelection = {}
--- "decoder:signal" -> count of routes issued, so only the newest reports.
--- @type table<string, integer>
local routeIssued = {}
--- decoder id -> its routes once every route sent to it has been answered.
--- @type table<integer, RoutePlan>
local routePlans = {}
--- decoder id -> signal -> number of the newest request that routes it.
--- @type table<integer, table<Signal, integer>>
local routeClaims = {}
--- How many requests have claimed routes.
local routeClaimCount = 0
--- decoder id -> the legs the proxy has disconnected that room off has yet to act on.
--- @type table<integer, { video: boolean, audio: boolean }>
local pendingRoomOff = {}
--- decoder id -> true when the driver's last output write turned it off or failed.
--- @type table<integer, boolean>
local outputTurnedOff = {}
--- endpoint key -> the endpoint, while its Endpoint Offline event is being held back.
--- @type table<string, { kind: EndpointKind, id: integer }>
local heldOffline = {}
--- endpoint key -> os.time() until which its outage events are held back.
--- @type table<string, integer>
local quietUntil = {}
--- Whether an outage that was announced is still open (for All Endpoints Online).
local anyOffline = false
--- Encoder inputs and decoder outputs this size of the driver declares.
local encoderSlots, decoderSlots = 0, 0
--- Endpoints waiting for their bindings, in discovery order.
--- @type { kind: EndpointKind, id: integer }[]
local registrationQueue = {}
--- endpoint key -> true while the endpoint is in registrationQueue.
--- @type table<string, boolean>
local registrationQueued = {}
--- decoder id -> true once RS-232 Follows Video has said it skips that decoder.
--- @type table<integer, boolean>
local guestRouteNoted = {}
--#ifdef DRIVERCENTRAL
--- Errors raised before late init turned Cloud Monitoring on, held for its first report.
--- @type { source: string, error: string }[]|nil
local heldErrors = {}
--#endif

--- The serial pass-through for controller firmware on which only one works. On any
--- other, Serial Pass-Through decides.
local SERIAL_PASS_THROUGH_BY_FIRMWARE = {
  -- There is no SENDGUEST; guest mode carries bytes both ways.
  ["1.10.01"] = "Two-Way",
}

--- The serial pass-through the controller's firmware leaves, if it leaves only one.
--- @return string|nil mode "Two-Way", "Send Only", or nil where the property decides.
local function firmwareSerialPassThrough()
  local firmware = system and system.firmware or Properties["Controller Firmware"]
  local version = tostring(firmware or ""):match("^(%d+%.%d+%.%d+)")
  return version and SERIAL_PASS_THROUGH_BY_FIRMWARE[version] or nil
end

--- Whether serial goes out in guest mode, so a device's replies come back.
--- @return boolean twoWay True for Two-Way.
local function serialTwoWay()
  return (firmwareSerialPassThrough() or Properties["Serial Pass-Through"]) ~= "Send Only"
end

--- Shows Serial Pass-Through only where the firmware leaves a choice, and the
--- reply wait only for Two-Way.
local function showSerialProperties()
  local fixed = firmwareSerialPassThrough()
  C4:SetPropertyAttribs("Serial Pass-Through", fixed and constants.HIDE_PROPERTY or constants.SHOW_PROPERTY)
  C4:SetPropertyAttribs(
    "Serial Reply Wait (Milliseconds)",
    serialTwoWay() and constants.SHOW_PROPERTY or constants.HIDE_PROPERTY
  )
end

--------------------------------------------------------------------------------
-- Errors
--------------------------------------------------------------------------------

--- Runs `fn`. An error it raises is logged and, in the DriverCentral build, reported, and goes no further, so the
--- start-up step or callback after it still runs.
--- @param source string What failed, as Cloud Monitoring groups it.
--- @param fn function The work.
--- @param subject string|nil What it was working on, for the log.
local function guarded(source, fn, subject)
  xpcall(fn, function(err)
    local full = debug.traceback(tostring(err), 2)
    log:error("%s failed%s: %s", source, subject and (" for " .. subject) or "", full)
    --#ifdef DRIVERCENTRAL
    -- Given no traceback, lib.diagnostics splits the whole one into its message and traceback.
    if heldErrors then
      heldErrors[#heldErrors + 1] = { source = source, error = full }
    else
      diagnostics:captureError(full, nil, source)
    end
    --#endif
  end)
end

--- Reports the errors held since init, once Cloud Monitoring is on, and reports later ones as they happen.
local function reportHeldErrors()
  --#ifdef DRIVERCENTRAL
  for _, held in ipairs(heldErrors or {}) do
    diagnostics:captureError(held.error, nil, held.source)
  end
  heldErrors = nil
  --#endif
end

--------------------------------------------------------------------------------
-- Endpoint naming
--------------------------------------------------------------------------------

--- "Encoder 3" / "Decoder 3".
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @return string label The label.
local function endpointLabel(kind, id)
  return (kind == ENC and "Encoder " or "Decoder ") .. tostring(id)
end

--- "Decoder 3 - Living Room TV", for programming lists and reports.
--- @param endpoint Endpoint The endpoint.
--- @return string choice The display string.
local function endpointChoice(endpoint)
  local label = endpointLabel(endpoint.kind, endpoint.id)
  if IsEmpty(endpoint.name) then
    return label
  end
  return label .. " - " .. endpoint.name
end

--- Reads an endpoint back from a programming choice ("Decoder 3 - ...").
--- @param choice string|nil The chosen value.
--- @return EndpointKind|nil kind The endpoint kind.
--- @return integer|nil id The endpoint id.
local function parseEndpointChoice(choice)
  local word, id = tostring(choice or ""):match("^%s*(%a+)%s+(%d+)")
  if word == "Encoder" then
    return ENC, tonumber(id)
  elseif word == "Decoder" then
    return DEC, tonumber(id)
  end
  return nil, nil
end

--- Programming choices for endpoints of one kind (or both).
--- @param kind EndpointKind|nil The kind, or nil for encoders then decoders.
--- @return string[] choices The choices.
local function endpointChoices(kind)
  local choices = {}
  for _, k in ipairs({ ENC, DEC }) do
    if kind == nil or kind == k then
      for _, endpoint in ipairs(system:list(k)) do
        choices[#choices + 1] = endpointChoice(endpoint)
      end
    end
  end
  return choices
end

--------------------------------------------------------------------------------
-- Programming: one fixed set of events and conditionals for the whole system
--------------------------------------------------------------------------------

--- The endpoint an endpoint event is about, as the conditionals read it.
--- @class EventEndpoint
--- @field kind EndpointKind The endpoint kind.
--- @field id integer The endpoint id.
--- @field signal boolean|nil Encoder Signal Changed: whether the input signal is now present.
--- @field display boolean|nil Decoder Display Changed: whether the display is now connected.

--- A queued event.
--- @class Announcement
--- @field seq integer Its place in the order events are queued, kept across reloads.
--- @field event string The event name (driver.xml).
--- @field kind EndpointKind|nil The endpoint it is about; nil for All Endpoints Online.
--- @field id integer|nil The endpoint id.
--- @field signal boolean|nil Encoder Signal Changed: whether the input signal is now present.
--- @field display boolean|nil Decoder Display Changed: whether the display is now connected.

--- Events waiting to fire, oldest first.
--- @type Announcement[]
local announceQueue = {}
--- Whether the announce timer is running.
local announcing = false
--- seq of the newest event queued.
local lastSeq = 0
--- Whether announceQueue has gained or lost events, other than by firing them,
--- since storage last had it.
local queueChanged = false
--- What the most recent endpoint event was about.
--- @type EventEndpoint|nil
local eventEndpoint = nil
--- list_items each programming conditional was last registered with in this load.
--- @type table<string, string>
local registeredLists = {}

--- Fires the next queued event, then waits ANNOUNCE_GAP_MS before the one after.
--- A change withdraws the queued events it undoes, except All Endpoints Online:
--- an endpoint can go offline again while the returns before it are still
--- firing, and then it no longer holds.
local function announceNext()
  local item, taken
  while #announceQueue > 0 do
    taken = table.remove(announceQueue, 1)
    if taken.event ~= "All Endpoints Online" or system:offlineCount() == 0 then
      item = taken
      break
    end
    log:debug("Dropping %s: an endpoint is offline again", taken.event)
  end
  if taken then
    -- Every event up to this one is dealt with; a reload replays only those after it.
    persist:set(constants.ANNOUNCED_PERSIST_KEY, taken.seq)
  end
  if not item then
    announcing = false
    return
  end
  if item.kind then
    eventEndpoint = { kind = item.kind, id = item.id, signal = item.signal, display = item.display }
    log:debug("Firing %s for %s", item.event, endpointLabel(item.kind, item.id))
  else
    log:debug("Firing %s", item.event)
  end
  C4:FireEvent(item.event)
  SetTimer("Announce", ANNOUNCE_GAP_MS, announceNext)
end

--- Starts the announce timer if events are waiting and it is not running.
local function startAnnouncing()
  if not announcing and #announceQueue > 0 then
    announcing = true
    SetTimer("Announce", ANNOUNCE_START_MS, announceNext)
  end
end

--- Queues one of the driver's events.
--- @param event string The event name (driver.xml).
--- @param kind EndpointKind|nil The endpoint the event is about; nil for a system event.
--- @param id integer|nil The endpoint id.
--- @param state { signal: boolean|nil, display: boolean|nil }|nil The new reading the event reports.
local function announce(event, kind, id, state)
  lastSeq = lastSeq + 1
  announceQueue[#announceQueue + 1] = {
    seq = lastSeq,
    event = event,
    kind = kind,
    id = id,
    signal = state and state.signal,
    display = state and state.display,
  }
  queueChanged = true
  startAnnouncing()
end

--- Takes a queued event off the queue before it fires.
--- @param event string The event name.
--- @param kind EndpointKind|nil The endpoint it is about.
--- @param id integer|nil The endpoint id.
--- @return boolean withdrawn True if one was waiting.
local function withdraw(event, kind, id)
  for i, item in ipairs(announceQueue) do
    if item.event == event and item.kind == kind and item.id == id then
      table.remove(announceQueue, i)
      queueChanged = true
      return true
    end
  end
  return false
end

--- Takes every queued event about an endpoint off the queue.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
local function withdrawAll(kind, id)
  for i = #announceQueue, 1, -1 do
    if announceQueue[i].kind == kind and announceQueue[i].id == id then
      table.remove(announceQueue, i)
      queueChanged = true
    end
  end
end

--- Writes the queue to storage if it changed. A poll's events reach storage with
--- the health they report, so a reload before they fire still fires them.
local function saveAnnouncements()
  if not queueChanged then
    return
  end
  queueChanged = false
  persist:set(constants.ANNOUNCEMENTS_PERSIST_KEY, #announceQueue > 0 and announceQueue or nil)
end

--- Queues again the events a previous load had queued and not yet fired.
local function restoreAnnouncements()
  local through = tointeger(persist:get(constants.ANNOUNCED_PERSIST_KEY)) or 0
  lastSeq = through
  local stored = persist:get(constants.ANNOUNCEMENTS_PERSIST_KEY, {})
  for _, item in ipairs(type(stored) == "table" and stored or {}) do
    local seq = type(item) == "table" and tointeger(item.seq) or nil
    if seq and seq > through and type(item.event) == "string" then
      lastSeq = math.max(lastSeq, seq)
      local kind, id = item.kind, tointeger(item.id)
      if kind == nil or (type(kind) == "string" and system:get(kind, id)) then
        announceQueue[#announceQueue + 1] = {
          seq = seq,
          event = item.event,
          kind = kind,
          id = id,
          signal = item.signal,
          display = item.display,
        }
      end
    end
  end
  table.sort(announceQueue, function(a, b)
    return a.seq < b.seq
  end)
  if #announceQueue > 0 then
    log:info("Firing %d event(s) queued before the driver was reloaded", #announceQueue)
  end
  startAnnouncing()
end

--- Forgets queued events and the event endpoint.
local function resetAnnouncements()
  CancelTimer("Announce")
  announceQueue, announcing, eventEndpoint, lastSeq, queueChanged = {}, false, nil, 0, false
  persist:delete(constants.ANNOUNCEMENTS_PERSIST_KEY)
  persist:delete(constants.ANNOUNCED_PERSIST_KEY)
end

--- Applies a BOOL conditional's VALUE and LOGIC to a state. An unknown state is
--- false whichever value is tested.
--- @param tParams table The conditional parameters.
--- @param trueText string The true_text of the conditional.
--- @param state boolean|nil The state.
--- @return boolean result The result.
local function boolTest(tParams, trueText, state)
  if state == nil then
    return false
  end
  local test = Select(tParams, "VALUE") == trueText
  if Select(tParams, "LOGIC") == "NOT_EQUAL" then
    return test ~= state
  end
  return test == state
end

function TC.EVENT_ENDPOINT_SIGNAL(_strConditionName, tParams)
  return boolTest(tParams, "Present", eventEndpoint and eventEndpoint.signal)
end

function TC.EVENT_ENDPOINT_DISPLAY(_strConditionName, tParams)
  return boolTest(tParams, "Connected", eventEndpoint and eventEndpoint.display)
end

--- The known endpoint a LIST conditional's chosen item names. Only the
--- "Decoder 3" part is read, so a renamed endpoint still matches.
--- @param tParams table The conditional parameters.
--- @return Endpoint|nil endpoint The endpoint, or nil for an item that names none.
local function chosenEndpoint(tParams)
  local kind, id = parseEndpointChoice(Select(tParams, "VALUE"))
  return kind and system:get(kind, id) or nil
end

--- The conditionals whose list is the discovered endpoints. An item that names
--- no known endpoint is false in each.
local PROGRAMMING_CONDITIONALS = {
  {
    key = "event_endpoint",
    config = {
      type = "LIST",
      condition_statement = "Event endpoint",
      description = "NAME event endpoint is LOGIC STRING",
    },
    test = function(_strConditionName, tParams)
      local endpoint = chosenEndpoint(tParams)
      if not endpoint then
        return false
      end
      local matched = eventEndpoint ~= nil and eventEndpoint.kind == endpoint.kind and eventEndpoint.id == endpoint.id
      if Select(tParams, "LOGIC") == "NOT_EQUAL" then
        return not matched
      end
      return matched
    end,
  },
  {
    key = "endpoint_online",
    config = {
      type = "LIST",
      condition_statement = "Endpoint is online",
      description = "NAME endpoint STRING is online",
    },
    test = function(_strConditionName, tParams)
      local endpoint = chosenEndpoint(tParams)
      return endpoint ~= nil and endpoint.online == true
    end,
  },
  {
    key = "endpoint_offline",
    config = {
      type = "LIST",
      condition_statement = "Endpoint is offline",
      description = "NAME endpoint STRING is offline",
    },
    test = function(_strConditionName, tParams)
      local endpoint = chosenEndpoint(tParams)
      return endpoint ~= nil and endpoint.online ~= true
    end,
  },
}

--- Whether the conditionals' lists are waiting to be rebuilt.
local listsStale = false

--- Registers the programming conditionals with the current endpoint list. Their
--- tests live only in memory, so this runs on every start; after that, only a
--- changed list is written.
local function refreshConditionals()
  CancelTimer("RefreshConditionals")
  CancelTimer("RefreshConditionalsLatest")
  listsStale = false
  local items = {}
  for _, choice in ipairs(endpointChoices(nil)) do
    -- list_items is one comma-joined string, and names come from the controller.
    items[#items + 1] = (choice:gsub(",", " "))
  end
  local list = table.concat(items, ",")
  for _, definition in ipairs(PROGRAMMING_CONDITIONALS) do
    if registeredLists[definition.key] ~= list then
      local config = TableDeepCopy(definition.config)
      config.list_items = list
      conditionals:upsertConditional(constants.NS_PROGRAMMING, definition.key, config, definition.test)
      registeredLists[definition.key] = list
    end
  end
end

--- Rebuilds the conditionals' lists once a run of discoveries or renames is
--- over, or CONDITIONAL_LIST_MAX_DELAY_MS after the first of them while it lasts.
local function refreshConditionalsSoon()
  SetTimer("RefreshConditionals", CONDITIONAL_LIST_DELAY_MS, refreshConditionals)
  if not listsStale then
    listsStale = true
    SetTimer("RefreshConditionalsLatest", CONDITIONAL_LIST_MAX_DELAY_MS, refreshConditionals)
  end
end

--------------------------------------------------------------------------------
-- Status reporting
--------------------------------------------------------------------------------

--- Writes the Driver Status line.
--- @param text string The status.
local function setStatus(text)
  C4:UpdateProperty("Driver Status", text)
end

--- Whether the license gate holds the driver stopped. An OSS build has no gate.
--- @return boolean
local function stopped()
  local held = false
  --#ifdef DRIVERCENTRAL
  held = not drivercentral:licensed()
  --#endif
  return held
end

--- Shows what the last status said: the Endpoints summary, the Offline Endpoints
--- variable, the Driver Status while connected, and a new controller firmware with
--- the serial properties that depend on it. Queues All Endpoints Online when the last
--- offline endpoint is back.
local function updateSummary()
  local encoders, decoders = #system:list(ENC), #system:list(DEC)
  local offline = system:offlineCount()
  local summary = string.format(
    "%d encoder%s, %d decoder%s",
    encoders,
    encoders == 1 and "" or "s",
    decoders,
    decoders == 1 and "" or "s"
  )
  if offline > 0 then
    summary = summary .. string.format(" (%d offline)", offline)
  end
  UpdateProperty("Endpoints", summary)
  values:update("Offline Endpoints", offline, "NUMBER")
  if controller and controller:getState() == Controller.State.CONNECTED then
    setStatus(offline > 0 and string.format("Connected (%d offline)", offline) or "Connected")
  end
  if system.firmware and system.firmware ~= Properties["Controller Firmware"] then
    UpdateProperty("Controller Firmware", system.firmware)
    showSerialProperties()
    local fixed = firmwareSerialPassThrough()
    if fixed then
      log:info("Controller firmware %s: serial pass-through is %s", system.firmware, fixed)
    end
  end
  -- Edge-detect "everything is back" so the event means something. One still
  -- waiting moves behind the Endpoint Online events just queued.
  if offline == 0 and anyOffline then
    withdraw("All Endpoints Online")
    announce("All Endpoints Online")
  end
  -- An outage held back after a reboot was not announced, so its end is not either.
  anyOffline = offline > 0 and (anyOffline or offline > TableLength(heldOffline))
end

--------------------------------------------------------------------------------
-- Proxy route notifications
--------------------------------------------------------------------------------

--- Maps a proxy connection id to the decoder it stands for.
--- @param connection integer|nil The connection id (2000+, 4000+, or 7000+).
--- @return integer|nil decoder The decoder id.
local function connectionDecoder(connection)
  connection = tonumber(connection)
  if not connection then
    return nil
  end
  local group = math.floor(connection / 1000)
  if group ~= 2 and group ~= 4 and group ~= 7 then
    return nil
  end
  return connection % 1000 + 1
end

--- Maps a proxy connection id to the encoder it stands for.
--- @param connection integer|nil The connection id (1000+ or 3000+).
--- @return integer|nil encoder The encoder id; 0 for "no input" (-1 or 0).
local function connectionEncoder(connection)
  connection = tonumber(connection)
  if not connection then
    return nil
  end
  if connection <= 0 then
    return 0
  end
  local group = math.floor(connection / 1000)
  if group ~= 1 and group ~= 3 then
    return nil
  end
  return connection % 1000 + 1
end

--- Reads this size's encoder input and decoder output counts from its AV switch
--- capabilities, so routes beyond them are not reported to the proxy.
local function readAvSlots()
  local capabilities = ParseXml("<root>" .. tostring(C4:GetDriverConfigInfo("capabilities") or "") .. "</root>")
  encoderSlots = tointeger(Select(capabilities, "root", "video_consumer_count")) or 0
  decoderSlots = tointeger(Select(capabilities, "root", "video_provider_count")) or 0
end

--- Tells the proxy which input feeds an output, only when it changed.
--- @param decoder integer The decoder id.
--- @param encoder integer|nil The encoder id; 0 or nil for none.
--- @param leg string "VIDEO" or "AUDIO".
local function notifyRoute(decoder, encoder, leg)
  if decoder < 1 or decoder > decoderSlots then
    return
  end
  local output = constants.DECODER_CONNECTION_BASE + decoder
  local input = -1
  if encoder and encoder >= 1 and encoder <= encoderSlots then
    input = constants.ENCODER_CONNECTION_BASE + encoder
  end
  local key = output .. ":" .. leg
  if reportedRoutes[key] == input then
    return
  end
  reportedRoutes[key] = input
  SendToProxy(constants.AVSWITCH_BINDING, "INPUT_OUTPUT_CHANGED", {
    INPUT = tostring(input),
    OUTPUT = tostring(output),
    AUDIO = leg == "AUDIO" and "True" or "False",
    VIDEO = leg == "VIDEO" and "True" or "False",
  }, "NOTIFY")
end

--------------------------------------------------------------------------------
-- Per-endpoint IR and serial bindings
--------------------------------------------------------------------------------

--- The device bound to one of the driver's provider bindings.
--- @param bindingId integer The binding id.
--- @param hint integer|nil The device id OnBindingChanged supplied.
--- @return integer|nil deviceId The bound device, if any.
local function boundConsumer(bindingId, hint)
  if tonumber(hint) and tonumber(hint) ~= 0 then
    return tonumber(hint)
  end
  local devices = C4:GetBoundConsumerDevices(C4:GetDeviceID(), bindingId) or {}
  for deviceId, _ in pairs(devices) do
    return tonumber(deviceId)
  end
  return nil
end

--- Pushes the bound device driver's serial settings to the endpoint's port.
--- @param bindingId integer The RS_232 binding id.
--- @param deviceId integer|nil The bound device, if known.
local function syncSerialBinding(bindingId, deviceId)
  local port = serialPorts[bindingId]
  if not port then
    return
  end
  local consumer = boundConsumer(bindingId, deviceId)
  if consumer then
    port:applySettings(Protocol.parseSerialSettings(C4:GetDeviceData(consumer, "serialsettings")))
  end
end

--- Sends again the serial settings that endpoints refused while they were offline,
--- to those that are back.
local function retrySerialSettings()
  for _, port in pairs(serialPorts) do
    port:retrySettings()
  end
end

--- Re-applies serial settings for every bound RS_232 binding (after a reconnect).
local function syncAllSerialBindings()
  for bindingId, _ in pairs(serialPorts) do
    syncSerialBinding(bindingId, nil)
  end
end

--- Creates (or re-attaches handlers to) an endpoint's IR and RS_232 bindings.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
local function attachEndpointBindings(kind, id)
  local key = System.key(kind, id)
  local label = endpointLabel(kind, id)

  local irBinding = bindings:getOrAddDynamicBinding(constants.NS_IR, key, "CONTROL", true, label .. " IR", "IR_OUT")
  if irBinding then
    local emitter = irEmitters[irBinding.bindingId]
      or IrEmitter:new({
        name = label .. " IR",
        send = function(words)
          -- A code of more than 16 burst pairs is answered three seconds after it goes
          -- out, which `slow` keeps out of the measured answer time.
          return controller:request(Protocol.irSend(kind, id, words), { priority = HIGH, slow = true })
        end,
        honorRepeat = function()
          return Properties["Honor IR Repeat Count"] ~= "No"
        end,
      })
    irEmitters[irBinding.bindingId] = emitter
    RFP[irBinding.bindingId] = function(_idBinding, strCommand, tParams)
      emitter:handle(strCommand, Select(tParams, "data"))
    end
    OBC[irBinding.bindingId] = function(_idBinding, _strClass, bIsBound)
      if not bIsBound then
        emitter:stop()
      end
    end
  end

  local serialBinding =
    bindings:getOrAddDynamicBinding(constants.NS_SERIAL, key, "CONTROL", true, label .. " RS-232", "RS_232")
  if serialBinding then
    local bindingId = serialBinding.bindingId
    local port = serialPorts[bindingId]
      or SerialPort:new({
        name = label .. " RS-232",
        kind = kind,
        id = id,
        request = function(command, opts)
          return controller:request(command, opts)
        end,
        exchange = function(bytes, opts)
          return controller:exchange(kind, id, bytes, opts)
        end,
        deliver = function(bytes)
          SendToProxy(bindingId, "SERIAL_DATA", C4:Base64Encode(bytes), "NOTIFY")
        end,
        twoWay = serialTwoWay,
        replyWaitMs = function()
          return tointeger(Properties["Serial Reply Wait (Milliseconds)"]) or 1000
        end,
        reachable = function()
          return system:isReachable(kind, id)
        end,
        reapply = function()
          syncSerialBinding(bindingId, nil)
        end,
        configured = function()
          system:noteGuest(kind, id)
        end,
      })
    serialPorts[bindingId] = port
    RFP[bindingId] = function(_idBinding, strCommand, tParams)
      if strCommand == "SEND" then
        local data = Select(tParams, "data")
        if not IsEmpty(data) then
          port:send(C4:Base64Decode(data))
        end
      end
    end
    OBC[bindingId] = function(_idBinding, _strClass, bIsBound, otherDeviceId)
      -- Without a connection, as when Director calls this at start-up, the settings
      -- go out on connect.
      if bIsBound and controller and controller:getState() == Controller.State.CONNECTED then
        syncSerialBinding(bindingId, otherDeviceId)
      end
    end
  end
end

--- An endpoint's serial port, once its bindings are there.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @return SerialPort|nil port
local function serialPortOf(kind, id)
  local binding = bindings:getDynamicBinding(constants.NS_SERIAL, System.key(kind, id))
  return binding and serialPorts[binding.bindingId]
end

--- Stops every IR emitter and serial port. After the controller's stop, which
--- rejects what they have on its way.
local function stopWorkers()
  for _, emitter in pairs(irEmitters) do
    emitter:stop()
  end
  for _, port in pairs(serialPorts) do
    port:stop()
  end
end

--- Removes an endpoint's bindings and stops their workers.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
local function detachEndpointBindings(kind, id)
  local key = System.key(kind, id)
  local irBinding = bindings:getDynamicBinding(constants.NS_IR, key)
  if irBinding and irEmitters[irBinding.bindingId] then
    irEmitters[irBinding.bindingId]:stop()
    irEmitters[irBinding.bindingId] = nil
  end
  local serialBinding = bindings:getDynamicBinding(constants.NS_SERIAL, key)
  if serialBinding and serialPorts[serialBinding.bindingId] then
    serialPorts[serialBinding.bindingId]:stop()
    serialPorts[serialBinding.bindingId] = nil
  end
  bindings:deleteBinding(constants.NS_IR, key)
  bindings:deleteBinding(constants.NS_SERIAL, key)
end

--------------------------------------------------------------------------------
-- Endpoint registration (bindings)
--------------------------------------------------------------------------------

--- Registers the next queued endpoint, then yields to Director before the next.
local function registerNextEndpoint()
  local nextEndpoint = table.remove(registrationQueue, 1)
  if nextEndpoint then
    local kind, id = nextEndpoint.kind, nextEndpoint.id
    registrationQueued[System.key(kind, id)] = nil
    if system:get(kind, id) then
      guarded("registerEndpoint", function()
        attachEndpointBindings(kind, id)
      end, endpointLabel(kind, id))
    end
  end
  if #registrationQueue > 0 then
    SetTimer("Registration", REGISTRATION_TICK_MS, registerNextEndpoint)
  end
end

--- Queues an endpoint's bindings for registration.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
local function queueRegistration(kind, id)
  local key = System.key(kind, id)
  if registrationQueued[key] then
    return
  end
  registrationQueued[key] = true
  registrationQueue[#registrationQueue + 1] = { kind = kind, id = id }
  if #registrationQueue == 1 then
    SetTimer("Registration", REGISTRATION_TICK_MS, registerNextEndpoint)
  end
end

--------------------------------------------------------------------------------
-- Health
--------------------------------------------------------------------------------

--- Whether an endpoint's outage events are being held back after a reboot.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @return boolean quiet True while the reboot grace period runs.
local function isQuiet(kind, id)
  local untilTime = quietUntil[System.key(kind, id)]
  return untilTime ~= nil and os.time() < untilTime
end

--- Announces held-back outages whose grace has ended, and offline alerts that are due.
local function checkHealth()
  if not system then
    return
  end
  local now = os.time()
  -- An endpoint that is still offline when its reboot grace ends is announced then.
  for key, held in pairs(heldOffline) do
    if not isQuiet(held.kind, held.id) then
      heldOffline[key] = nil
      log:warn("%s did not come back after its reboot", endpointLabel(held.kind, held.id))
      announce("Endpoint Offline", held.kind, held.id)
      anyOffline = true
    end
  end
  local thresholdS = (tointeger(Properties["Offline Alert (Minutes)"]) or 5) * 60
  local repeatS = (tointeger(Properties["Offline Alert Repeat (Minutes)"]) or 0) * 60
  -- An endpoint has at most one alert waiting, so repeats cannot outrun the queue.
  local alertWaiting = {}
  for _, item in ipairs(announceQueue) do
    if item.event == "Endpoint Offline Alert" then
      alertWaiting[System.key(item.kind, item.id)] = true
    end
  end
  local due = system:dueAlerts(now, thresholdS, repeatS, function(endpoint)
    return alertWaiting[System.key(endpoint.kind, endpoint.id)] == true or isQuiet(endpoint.kind, endpoint.id)
  end)
  for _, endpoint in ipairs(due) do
    log:warn(
      "%s has been offline for %d minute(s)",
      endpointLabel(endpoint.kind, endpoint.id),
      System.offlineMinutes(endpoint, now)
    )
    announce("Endpoint Offline Alert", endpoint.kind, endpoint.id)
  end
end

--- Defined below handleChanges, which both uses it and is used by its reply.
local wantDetail

--- Turns system changes into events and proxy notifications. A change that
--- undoes one whose event has not fired yet withdraws that event instead of
--- queuing its own, so no event fires about a state the driver knows has passed.
--- @param changes SystemChange[] The changes.
local function handleChanges(changes)
  for _, change in ipairs(changes) do
    local kind, id, value = change.kind, change.id, change.value
    local label = endpointLabel(kind, id)
    if change.type == "added" then
      log:info("Discovered %s", label)
      queueRegistration(kind, id)
      wantDetail(kind, id)
      refreshConditionalsSoon()
    elseif change.type == "online" then
      log:info("%s is back online", label)
      -- A route to every decoder that it refused while offline is in effect now.
      wantDetail(kind, id)
      local key = System.key(kind, id)
      withdraw("Endpoint Offline Alert", kind, id)
      if heldOffline[key] then
        -- Back before its outage was ever announced.
        heldOffline[key] = nil
      elseif not withdraw("Endpoint Offline", kind, id) then
        announce("Endpoint Online", kind, id)
      end
    elseif change.type == "offline" then
      log:warn("%s is offline", label)
      if isQuiet(kind, id) then
        heldOffline[System.key(kind, id)] = { kind = kind, id = id }
      elseif not withdraw("Endpoint Online", kind, id) then
        announce("Endpoint Offline", kind, id)
      end
    elseif change.type == "signal" then
      if not withdraw("Encoder Signal Changed", kind, id) then
        announce("Encoder Signal Changed", kind, id, { signal = value == true })
      end
    elseif change.type == "display" then
      if not withdraw("Decoder Display Changed", kind, id) then
        announce("Decoder Display Changed", kind, id, { display = value == true })
      end
    elseif change.type == "route" then
      -- A switch outside the driver: the detail has the sources in effect.
      wantDetail(kind, id)
    elseif change.type == "source" then
      notifyRoute(id, value, "VIDEO")
    elseif change.type == "audio" then
      notifyRoute(id, value, "AUDIO")
    elseif change.type == "name" then
      log:info("%s is named '%s'", label, value)
      refreshConditionalsSoon()
    elseif change.type == "mode" then
      log:info("%s is in %s mode", label, value == "VW" and "video wall" or "matrix")
      -- A decoder in a wall is on the wall's source.
      wantDetail(kind, id)
    end
  end
end

--- Endpoints whose detail is wanted, fetched one after another so that a large
--- system cannot fill the command queue.
--- @type { kind: EndpointKind, id: integer }[]
local detailWanted = {}
--- Keys of the endpoints in detailWanted.
--- @type table<string, boolean>
local detailWantedKeys = {}
--- Whether a detail request is in flight.
local detailFetching = false
--- Whether every endpoint's detail is wanted once the next status has been applied.
local detailsDue = false

--- Fetches the next wanted detail, and the one after it when that is answered.
local function fetchWantedDetails()
  if detailFetching then
    return
  end
  local wanted = table.remove(detailWanted, 1)
  if not wanted then
    -- The sweep is over: one save for every detail it changed.
    system:save()
    return
  end
  local kind, id = wanted.kind, wanted.id
  local key = System.key(kind, id)
  detailWantedKeys[key] = nil
  detailFetching = true
  local queued = false
  controller:request(Protocol.getEndpointStatus(kind, id), { priority = LOW }):next(function(lines)
    detailFetching = false
    handleChanges(system:applyDetail(kind, Protocol.parseEndpointStatus(kind, lines), os.time()))
    local endpoint = system:get(kind, id)
    local port = endpoint and endpoint.guestEnabled == false and serialPortOf(kind, id)
    if port then
      port:noteDisabled()
    end
    fetchWantedDetails()
  end, function(err)
    detailFetching = false
    log:debug("No detail for %s: %s", endpointLabel(kind, id), err)
    if not queued then
      -- Refused outright (the queue is full, or the session is closed), as the
      -- next would be: keep it, and let the next poll start the fetching again.
      detailWantedKeys[key] = true
      table.insert(detailWanted, 1, wanted)
    elseif controller:isReady() then
      fetchWantedDetails()
    end
    -- After a timeout the session is resynchronizing; the next poll carries on.
  end)
  queued = true
end

--- Asks for one endpoint's detail block (name, firmware, per-signal routes, output
--- state).
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @param later boolean|nil True to only note it; the caller starts the fetching.
wantDetail = function(kind, id, later)
  local key = System.key(kind, id)
  if not detailWantedKeys[key] then
    detailWantedKeys[key] = true
    detailWanted[#detailWanted + 1] = { kind = kind, id = id }
  end
  if not later then
    fetchWantedDetails()
  end
end

--- Endpoint keys still to refresh in the background detail sweep.
--- @type { kind: EndpointKind, id: integer }[]
local detailSweep = {}

--- Refreshes one endpoint's detail per poll, cycling through every endpoint.
local function sweepNextDetail()
  if #detailSweep == 0 then
    for _, kind in ipairs({ DEC, ENC }) do
      for _, endpoint in ipairs(system:list(kind)) do
        if endpoint.present then
          detailSweep[#detailSweep + 1] = { kind = kind, id = endpoint.id }
        end
      end
    end
  end
  local nextEndpoint = table.remove(detailSweep, 1)
  if nextEndpoint then
    wantDetail(nextEndpoint.kind, nextEndpoint.id)
  end
end

--- Asks for every endpoint's detail (after a connect, Refresh Status).
local function wantAllDetails()
  for _, kind in ipairs({ DEC, ENC }) do
    for _, endpoint in ipairs(system:list(kind)) do
      if endpoint.present then
        wantDetail(kind, endpoint.id, true)
      end
    end
  end
  fetchWantedDetails()
end

--- Writes whatever changed of the endpoints and the queued events, in the same
--- callback that changed them.
local function saveState()
  system:save()
  saveAnnouncements()
end

--- Reads the system status and applies it. Only what the poll timer asks for counts
--- toward an outage: a reading on a connect or by Refresh Status can fall right next
--- to a timed one, and the two would pass for consecutive polls.
--- @param timed boolean|nil True when the poll timer asks.
local function poll(timed)
  -- Not isReady(): a serial send has the command line for a second or two, and the
  -- poll waits its turn, or a device asked as often as the poll would hide every one.
  if controller:getState() ~= Controller.State.CONNECTED then
    return
  end
  pollDue = pollDue or timed == true
  if pollInFlight then
    return
  end
  pollInFlight = true
  controller
    :request(Protocol.getStatus(), { priority = LOW, key = "StatusPoll", timeoutMs = STATUS_TIMEOUT_MS })
    :next(function(lines)
      local extra = not pollDue
      pollInFlight, pollDue = false, false
      local status = Protocol.parseStatus(lines)
      if not status then
        log:warn("Unexpected reply to %s: %s", Protocol.getStatus(), lines)
        return
      end
      handleChanges(system:applyStatus(status, os.time(), extra))
      retrySerialSettings()
      updateSummary()
      checkHealth()
      saveState()
      if detailsDue then
        -- Only now is it known which restored endpoints are still there.
        detailsDue = false
        wantAllDetails()
      else
        sweepNextDetail()
      end
    end, function(err)
      pollInFlight, pollDue = false, false
      system:restartDebounce()
      log:warn("Status poll failed: %s", err)
    end)
end

--- (Re)starts the status poll timer, a whole interval from now.
local function restartPollTimer()
  local intervalS = tointeger(Properties["Poll Interval (Seconds)"]) or 10
  SetTimer("StatusPoll", math.max(MIN_POLL_INTERVAL_S, intervalS) * ONE_SECOND, function()
    poll(true)
  end, true)
end

--- (Re)starts the status poll and health check timers.
local function restartPolling()
  if stopped() then
    return
  end
  restartPollTimer()
  SetTimer("HealthCheck", HEALTH_CHECK_INTERVAL_MS, function()
    checkHealth()
    saveState()
  end, true)
end

--------------------------------------------------------------------------------
-- Routing
--------------------------------------------------------------------------------

--- Signals routed along with video, from the "... Follows Video" properties.
--- @return Signal[] signals The extra signals.
local function followSignals()
  local signals = {}
  if Properties["USB Follows Video"] == "Yes" then
    signals[#signals + 1] = Protocol.Signal.USB
  end
  if Properties["IR Follows Video"] == "Yes" then
    signals[#signals + 1] = Protocol.Signal.IR
  end
  if Properties["RS-232 Follows Video"] == "Yes" then
    signals[#signals + 1] = Protocol.Signal.RS232
  end
  if Properties["CEC Follows Video"] == "Yes" then
    signals[#signals + 1] = Protocol.Signal.CEC
  end
  return signals
end

--- Whether the controller refuses to route a signal to a decoder from an encoder.
--- @param endpoint Endpoint|nil The decoder.
--- @param signal Signal The signal.
--- @return boolean refused
local function routeRefused(endpoint, signal)
  -- The controller refuses an RS-232 route to a port set up for serial pass-through.
  return signal == Protocol.Signal.RS232 and endpoint ~= nil and endpoint.guestEnabled == true
end

--- @class RoutePlan : DecoderRoutes
--- @field unanswered integer How many routes sent to the decoder have no answer yet.

--- A decoder's routes as they will be once everything sent has been answered.
--- @param decoder integer The decoder id.
--- @return DecoderRoutes|nil routes Nil for a decoder that is not known.
local function plannedRoutes(decoder)
  return routePlans[decoder] or system:get(DEC, decoder)
end

--- Adds a route that is about to be sent to a decoder's plan. The plan is a record
--- of its own: a detail block on its way would put the old routes back.
--- @param decoder integer The decoder id.
--- @param signal Signal The signal.
--- @param encoder integer The encoder id (0 for no source).
--- @return RoutePlan plan The plan.
local function planRoute(decoder, signal, encoder)
  local plan = routePlans[decoder]
  if not plan then
    local now = system:get(DEC, decoder) or {}
    plan = {
      unanswered = 0,
      route = now.route,
      pins = now.pins and TableDeepCopy(now.pins),
      selected = now.selected and TableDeepCopy(now.selected),
      source = now.source,
      audioSource = now.audioSource,
    }
    routePlans[decoder] = plan
  end
  System.applyRoute(plan, signal, encoder)
  plan.unanswered = plan.unanswered + 1
  return plan
end

--- Counts an answer toward the plans a route was in. A plan ends with its last
--- answer, when the decoder itself has the routes, or with a route that failed.
--- @param plans table<integer, RoutePlan> decoder id -> its plan.
--- @param failed boolean Whether the route failed.
local function settlePlans(plans, failed)
  for decoder, plan in pairs(plans) do
    plan.unanswered = plan.unanswered - 1
    if routePlans[decoder] == plan and (failed or plan.unanswered == 0) then
      routePlans[decoder] = nil
    end
  end
end

--- Routes one signal and reports the result to the proxy.
--- @param decoder integer The decoder id (0 for every decoder).
--- @param encoder integer The encoder id (0 for no source).
--- @param signal Signal The signal.
--- @return Deferred result The controller's reply.
local function routeSignal(decoder, encoder, signal)
  local command = Protocol.switch(decoder, encoder, signal)
  local routeKey = decoder .. ":" .. signal
  routeIssued[routeKey] = (routeIssued[routeKey] or 0) + 1
  local issue = routeIssued[routeKey]
  local targets, plans = {}, {}
  if decoder == 0 then
    -- An offline decoder is refused, and still takes the route once it is back. One
    -- in a video wall is refused and keeps its source.
    for _, endpoint in ipairs(system:list(DEC)) do
      if endpoint.mode ~= "VW" and (encoder == 0 or not routeRefused(endpoint, signal)) then
        targets[#targets + 1] = endpoint.id
      end
    end
  else
    targets[1] = decoder
  end
  for _, target in ipairs(targets) do
    plans[target] = planRoute(target, signal, encoder)
  end
  return controller:request(command, { priority = URGENT, key = "Route:" .. routeKey }):next(function(lines)
    settlePlans(plans, false)
    -- A newer route for this leg replaced the queued command, and its reply
    -- resolves this call too; only the newest reports.
    if issue ~= routeIssued[routeKey] then
      return lines
    end
    if decoder == 0 then
      for _, line in ipairs(lines) do
        if line:find("[ERROR]", 1, true) then
          log:info("'%s': %s", command, line)
        end
      end
    end
    local video = signal == Protocol.Signal.VIDEO or signal == Protocol.Signal.ALL
    local audio = signal == Protocol.Signal.AUDIO or signal == Protocol.Signal.ALL
    for _, target in ipairs(targets) do
      system:noteRoute(target, signal, encoder, os.time())
      local endpoint = system:get(DEC, target)
      if video then
        notifyRoute(target, endpoint and endpoint.source or encoder, "VIDEO")
      end
      if audio then
        notifyRoute(target, endpoint and endpoint.audioSource or encoder, "AUDIO")
      end
    end
    return lines
  end, function(err)
    log:warn("'%s' failed: %s", command, err)
    settlePlans(plans, true)
    -- The controller may have made the route all the same, if only its answer was lost.
    for _, target in ipairs(targets) do
      wantDetail(DEC, target, true)
    end
    fetchWantedDetails()
    return reject(err)
  end)
end

--- Every signal a decoder routes.
local SIGNALS = {
  Protocol.Signal.VIDEO,
  Protocol.Signal.AUDIO,
  Protocol.Signal.IR,
  Protocol.Signal.RS232,
  Protocol.Signal.USB,
  Protocol.Signal.CEC,
}

--- Takes a decoder's signals for a request: an older one still working through its
--- decoders leaves them alone.
--- @param decoder integer The decoder id.
--- @param routes table<Signal, integer> The routes the request makes.
--- @param claim integer The request's number.
local function claimRoutes(decoder, routes, claim)
  local claims = routeClaims[decoder] or {}
  routeClaims[decoder] = claims
  for _, signal in ipairs(SIGNALS) do
    if routes[signal] or routes[Protocol.Signal.ALL] then
      claims[signal] = claim
    end
  end
end

--- Sends the commands for some of a decoder's signals, each to an encoder or to none
--- (0). A signal routed to an encoder is pinned to it. One routed to none is unpinned,
--- which leaves it on the decoder's whole route, so the whole route is cleared
--- too, once each other signal with no pin is pinned to the source it has. The
--- whole route is cleared even when it last read none, and is not what the others
--- are pinned to: a controller moves it to a pinned source some seconds after the
--- route, and they stay where they were. ALL sets the whole route and unpins every
--- signal.
--- @param decoder integer The decoder id, or 0 for every decoder, which takes no 0 routes.
--- @param routes table<Signal, integer> The encoder for each signal to route.
--- @return Deferred last The reply to the last command sent.
local function sendRoutes(decoder, routes)
  local whole = routes[Protocol.Signal.ALL]
  if whole then
    local last = routeSignal(decoder, whole, Protocol.Signal.ALL)
    for _, signal in ipairs(SIGNALS) do
      last = routeSignal(decoder, 0, signal)
    end
    return last
  end
  -- Read before this request's own routes change it.
  local planned = plannedRoutes(decoder)
  -- Not before the decoder's routes have been read: what the whole route carries is not known.
  local known = planned ~= nil and planned.pins ~= nil and planned.selected ~= nil
  local following = {}
  if known then
    for _, signal in ipairs(SIGNALS) do
      local field = Protocol.SignalField[signal]
      if planned.pins[field] == 0 and (planned.selected[field] or 0) ~= 0 then
        following[signal] = planned.selected[field]
      end
    end
  end
  local last = resolve()
  local unrouted = {}
  for _, signal in ipairs(SIGNALS) do
    if routes[signal] == 0 then
      unrouted[#unrouted + 1] = signal
    elseif routes[signal] then
      last = routeSignal(decoder, routes[signal], signal)
    end
  end
  if #unrouted == 0 then
    return last
  end
  if known then
    local endpoint = system:get(DEC, decoder)
    for _, signal in ipairs(SIGNALS) do
      if routes[signal] == nil and following[signal] and not routeRefused(endpoint, signal) then
        routeSignal(decoder, following[signal], signal)
      end
    end
    routeSignal(decoder, 0, Protocol.Signal.ALL)
  end
  for _, signal in ipairs(unrouted) do
    last = routeSignal(decoder, 0, signal)
  end
  return last
end

--- Routes several decoders one after another, each once the last one's commands have
--- been answered, so that many decoders cannot fill the command queue. A signal that
--- a newer request has routed meanwhile is left as that one has it, and a decoder in a
--- video wall is left out.
--- @param jobs { decoder: integer, routes: table<Signal, integer> }[] The decoders and their routes.
local function routeInTurn(jobs)
  routeClaimCount = routeClaimCount + 1
  local claim = routeClaimCount
  for _, job in ipairs(jobs) do
    claimRoutes(job.decoder, job.routes, claim)
  end
  local index = 0
  local function nextJob()
    index = index + 1
    local job = jobs[index]
    if not job then
      return
    end
    local endpoint = system:get(DEC, job.decoder)
    if endpoint and endpoint.mode == "VW" then
      log:info("Decoder %d is in video wall mode; not switching it", job.decoder)
      return nextJob()
    end
    local routes = {}
    for signal, encoder in pairs(job.routes) do
      if routeClaims[job.decoder][signal] == claim then
        routes[signal] = encoder
      end
    end
    if next(routes) == nil then
      return nextJob()
    end
    sendRoutes(job.decoder, routes):next(nextJob, function()
      -- The session takes commands while it resynchronizes after one went unanswered.
      if controller:isOpen() then
        nextJob()
      elseif index < #jobs then
        log:warn("Routing stopped: the connection was lost with %d decoder(s) to go", #jobs - index)
      end
    end)
  end
  nextJob()
end

--- Routes some of a decoder's signals, each to an encoder or to none (0).
--- @param decoder integer The decoder id (0 for every decoder).
--- @param routes table<Signal, integer> The encoder for each signal to route.
local function routeDecoder(decoder, routes)
  local jobs = {}
  local disconnects = false
  for signal, encoder in pairs(routes) do
    disconnects = disconnects or (encoder == 0 and signal ~= Protocol.Signal.ALL)
  end
  if decoder == 0 and disconnects then
    -- Each decoder has a whole route and pins of its own.
    for _, endpoint in ipairs(system:list(DEC)) do
      if endpoint.present then
        jobs[#jobs + 1] = { decoder = endpoint.id, routes = routes }
      end
    end
    routeInTurn(jobs)
    return
  end
  routeClaimCount = routeClaimCount + 1
  if decoder == 0 then
    for _, endpoint in ipairs(system:list(DEC)) do
      claimRoutes(endpoint.id, routes, routeClaimCount)
    end
  else
    claimRoutes(decoder, routes, routeClaimCount)
  end
  sendRoutes(decoder, routes)
end

--- Adds video, and the signals that follow it, to a decoder's routes.
--- @param routes table<Signal, integer> The routes to add to.
--- @param decoder integer The decoder id.
--- @param encoder integer The encoder id (0 for none).
local function routeVideo(routes, decoder, encoder)
  routes[Protocol.Signal.VIDEO] = encoder
  local endpoint = system:get(DEC, decoder)
  for _, signal in ipairs(followSignals()) do
    if routeRefused(endpoint, signal) then
      if not guestRouteNoted[decoder] then
        guestRouteNoted[decoder] = true
        log:info("Decoder %d's RS-232 port is set up for serial pass-through, so RS-232 does not follow video", decoder)
      end
    else
      routes[signal] = encoder
    end
  end
end

--- Turns a decoder's HDMI output on or off. Every output write goes through
--- here, and the intent is recorded when the command is issued, so a room
--- selection that arrives while it is queued or in flight still sees it.
--- @param decoder integer The decoder id.
--- @param on boolean True to turn the output on.
local function setDecoderOutput(decoder, on)
  system:noteOutput(decoder, on)
  outputTurnedOff[decoder] = (not on) or nil
  controller
    :request(Protocol.decoderOutput(decoder, on), { priority = URGENT, key = "Output:" .. decoder })
    :next(nil, function(err)
      log:warn("Could not turn decoder %d output %s: %s", decoder, on and "on" or "off", err)
      -- The output's state is unknown; the next selection turns it on again.
      outputTurnedOff[decoder] = true
    end)
end

--- Turns a decoder's output on unless it is known to be on. After a reload, a Reset
--- Driver or before discovery it is unknown until the decoder's detail has been
--- read, and room off may have turned it off before.
--- @param decoder integer The decoder id.
local function restoreOutput(decoder)
  local endpoint = system:get(DEC, decoder)
  if not outputTurnedOff[decoder] and endpoint and endpoint.videoOutput == true then
    return
  end
  setDecoderOutput(decoder, true)
end

--- Which legs a proxy routing message asks for.
--- @param tParams table The proxy parameters.
--- @return boolean video Whether the video leg is meant.
--- @return boolean audio Whether the audio leg is meant.
local function requestedLegs(tParams)
  local class = Select(tParams, "CLASS")
  if class == "VIDEO_SELECTION" then
    return true, false
  elseif class == "AUDIO_SELECTION" or class == "STEREO" then
    return false, true
  end
  local audio, video = Select(tParams, "AUDIO"), Select(tParams, "VIDEO")
  if audio == nil and video == nil then
    -- Programming-originated messages carry neither flag.
    return true, true
  end
  return toboolean(video), toboolean(audio)
end

--- Marks a decoder as just selected (see SELECTION_GUARD_MS).
--- @param decoder integer The decoder id.
local function markSelection(decoder)
  recentSelection[decoder] = true
  SetTimer("Selection:" .. decoder, SELECTION_GUARD_MS, function()
    recentSelection[decoder] = nil
  end)
end

--- Carries out the room-off action for a decoder.
--- @param decoder integer The decoder id.
--- @param video boolean Whether the video leg was disconnected.
--- @param audio boolean Whether the audio leg was disconnected.
local function roomOff(decoder, video, audio)
  local action = Properties["Room Off Action"]
  log:info("Room off on decoder %d (%s)", decoder, action)
  if action == "Disconnect Source" then
    local endpoint = system:get(DEC, decoder)
    if endpoint and endpoint.mode == "VW" then
      log:info("Decoder %d is in video wall mode; leaving its source connected", decoder)
      return
    end
    local routes = {}
    if video then
      routeVideo(routes, decoder, 0)
    end
    if audio then
      routes[Protocol.Signal.AUDIO] = 0
    end
    routeDecoder(decoder, routes)
  elseif action == "Turn Off Decoder Output" and video then
    setDecoderOutput(decoder, false)
  end
end

--- Calls off a pending room off (the room selected something, or reconnected).
--- @param decoder integer The decoder id.
local function cancelRoomOff(decoder)
  CancelTimer("RoomOff:" .. decoder)
  pendingRoomOff[decoder] = nil
end

--------------------------------------------------------------------------------
-- AV switch proxy handlers
--------------------------------------------------------------------------------

function RFP.SET_INPUT(idBinding, _strCommand, tParams)
  if idBinding ~= constants.AVSWITCH_BINDING then
    return
  end
  local decoder = connectionDecoder(Select(tParams, "OUTPUT"))
  local encoder = connectionEncoder(Select(tParams, "INPUT"))
  if not decoder or not encoder then
    log:warn("SET_INPUT with an unknown connection: %s", tParams)
    return
  end
  markSelection(decoder)
  cancelRoomOff(decoder)
  -- Room off may have turned the output off, whatever mode the decoder is in.
  restoreOutput(decoder)
  local endpoint = system:get(DEC, decoder)
  if endpoint and endpoint.mode == "VW" then
    log:info("Decoder %d is in video wall mode; not switching it", decoder)
    return
  end
  local video, audio = requestedLegs(tParams)
  log:debug("SET_INPUT encoder %d -> decoder %d (video=%s, audio=%s)", encoder, decoder, video, audio)
  local routes = {}
  if video then
    routeVideo(routes, decoder, encoder)
    if Properties["Audio Follows Video"] ~= "No" then
      audio = true
    end
  end
  if audio then
    routes[Protocol.Signal.AUDIO] = encoder
  end
  routeDecoder(decoder, routes)
end

function RFP.CONNECT_OUTPUT(idBinding, _strCommand, tParams)
  if idBinding ~= constants.AVSWITCH_BINDING then
    return
  end
  local decoder = connectionDecoder(Select(tParams, "OUTPUT"))
  if not decoder then
    return
  end
  cancelRoomOff(decoder)
  restoreOutput(decoder)
end

function RFP.DISCONNECT_OUTPUT(idBinding, _strCommand, tParams)
  if idBinding ~= constants.AVSWITCH_BINDING then
    return
  end
  local decoder = connectionDecoder(Select(tParams, "OUTPUT"))
  if not decoder or Properties["Room Off Action"] == "Leave Connected" then
    return
  end
  if recentSelection[decoder] then
    log:debug("Ignoring DISCONNECT_OUTPUT on decoder %d right after a selection", decoder)
    return
  end
  -- The proxy disconnects video and audio as separate messages; room off acts on
  -- every leg that arrives before the delay runs out.
  local video, audio = requestedLegs(tParams)
  local legs = pendingRoomOff[decoder] or { video = false, audio = false }
  legs.video, legs.audio = legs.video or video, legs.audio or audio
  pendingRoomOff[decoder] = legs
  SetTimer("RoomOff:" .. decoder, ROOM_OFF_DELAY_MS, function()
    pendingRoomOff[decoder] = nil
    roomOff(decoder, legs.video, legs.audio)
  end)
end

--------------------------------------------------------------------------------
-- Connection
--------------------------------------------------------------------------------

--- Applies the connection properties and (re)connects.
local function restartController()
  if stopped() then
    return
  end
  local method = Properties["Control Method"] == "Serial" and Controller.Method.SERIAL or Controller.Method.NETWORK
  local host = tostring(Properties["IP Address"] or ""):gsub("^%s+", ""):gsub("%s+$", "")
  controller:configure({
    method = method,
    host = host,
    port = tointeger(Properties["Port"]) or 23,
    serialBinding = constants.CONTROLLER_SERIAL_BINDING,
  })
  local serialProvider = C4:GetBoundProviderDevice(C4:GetDeviceID(), constants.CONTROLLER_SERIAL_BINDING)
  controller:setSerialBound(tonumber(serialProvider) ~= nil and tonumber(serialProvider) ~= 0)
  controller:start()
end

--- Called when the session with the controller first synchronizes after a connect.
local function onControllerReady()
  log:info("Connected to the ToVi controller")
  reportedRoutes = {}
  system:restartDebounce()
  detailWanted, detailWantedKeys, detailFetching, detailsDue = {}, {}, false, true
  -- A controller whose network was down lists every endpoint offline at first, for
  -- about ten seconds: two whole polls from here are the time it has to find them.
  restartPollTimer()
  poll()
  syncAllSerialBindings()
end

--- Mirrors the connection state into Driver Status, variables, and events.
--- @param state ControllerState The new state.
--- @param detail string|nil Extra detail.
local function onControllerState(state, detail)
  --#ifdef DRIVERCENTRAL
  -- Stopped by the license: no event for a controller that has not gone anywhere.
  if stopped() then
    setStatus(drivercentral.UNLICENSED_STATUS)
    values:update("Controller Online", false, "BOOL")
    return
  end
  if state == Controller.State.CONNECTING and resuming then
    setStatus(detail and ("Reconnecting (" .. detail .. ")") or "Connecting...")
    return
  end
  resuming = false
  --#endif
  local connected = state == Controller.State.CONNECTED
  if state == Controller.State.NOT_CONFIGURED then
    setStatus(Properties["Control Method"] == "Serial" and "Not configured" or "Enter the controller's IP address")
  elseif state == Controller.State.WAITING_BINDING then
    setStatus("Bind the Controller RS-232 connection to a serial port")
  elseif state == Controller.State.CONNECTING then
    setStatus(detail and ("Reconnecting (" .. detail .. ")") or "Connecting...")
  elseif state == Controller.State.CONNECTED then
    setStatus("Connected")
  elseif state == Controller.State.DISCONNECTED then
    setStatus("Disconnected: " .. tostring(detail or "unknown") .. " (retrying)")
  end
  values:update("Controller Online", connected, "BOOL")
  if connected ~= wasConnected then
    wasConnected = connected
    -- Destroying the driver (an update or a delete) closes the session, but the
    -- controller has not gone anywhere.
    if gInitialized then
      C4:FireEvent(connected and "Controller Connected" or "Controller Disconnected")
    end
  end
end

function TC.CONTROLLER_CONNECTED(_strConditionName, tParams)
  return boolTest(tParams, "Connected", wasConnected and not stopped())
end

--- Data from the controller's rear RS-232 port, when the control method is
--- Serial. Not one of the entry points the common handlers route, so it is
--- defined directly.
--- @param idBinding integer The binding the data arrived on.
--- @param strData string The data.
function ReceivedFromSerial(idBinding, strData)
  if idBinding == constants.CONTROLLER_SERIAL_BINDING and controller then
    controller:feedSerial(strData)
  end
end
--#ifdef DRIVERCENTRAL
-- Director calls this directly, outside the handler dispatchers.
ReceivedFromSerial = diagnostics:wrap(ReceivedFromSerial, "ReceivedFromSerial")
--#endif

OBC[constants.CONTROLLER_SERIAL_BINDING] = function(_idBinding, _strClass, bIsBound)
  if controller then
    controller:setSerialBound(bIsBound == true)
  end
end

--------------------------------------------------------------------------------
-- Multi-instance update coordination (OSS auto-update)
--------------------------------------------------------------------------------

--#ifndef DRIVERCENTRAL
--- Device ids of every instance of this driver, of any size, lowest first. The
--- lowest is the leader that runs update checks for every installed size.
--- @return integer[] ids The ids.
local function getDriverIds()
  local filenames = { C4:GetDriverFileName() }
  for _, filename in ipairs(driverFilenames) do
    if filename ~= filenames[1] then
      filenames[#filenames + 1] = filename
    end
  end
  local ids, seen = {}, {}
  for _, filename in ipairs(filenames) do
    for id in pairs(C4:GetDevicesByC4iName(filename) or {}) do
      id = tointeger(id)
      if id and not seen[id] then
        seen[id] = true
        ids[#ids + 1] = id
      end
    end
  end
  table.sort(ids)
  return ids
end

--- Updates the driver from GitHub releases.
--- @param forceUpdate? boolean Force the update even if the driver is up to date.
function UpdateDrivers(forceUpdate)
  log:trace("UpdateDrivers(%s)", forceUpdate)
  githubUpdater
    :updateAll(DRIVER_GITHUB_REPO, driverFilenames, Properties["Update Channel"] == "Prerelease", forceUpdate)
    :next(function(updatedDrivers)
      if not IsEmpty(updatedDrivers) then
        log:info("Updated driver(s): %s", table.concat(updatedDrivers, ","))
      else
        log:info("No driver updates available")
      end
    end, function(err)
      log:error("An error occurred updating drivers: %s", err)
    end)
end
--#endif

--------------------------------------------------------------------------------
-- Lifecycle
--------------------------------------------------------------------------------

function OnDriverInit()
  --#ifdef DRIVERCENTRAL
  drivercentral:startClient()
  --#else
  C4:AllowExecute(true)
  --#endif
  gInitialized = false
  log:setLogName(C4:GetDeviceData(C4:GetDeviceID(), "name"))
  log:setLogLevel(Properties["Log Level"])
  log:setLogMode(Properties["Log Mode"])
  log:trace("OnDriverInit()")
  readAvSlots()

  -- Director resolves stored connections before OnDriverLateInit, so dynamic
  -- bindings and variables must exist by the end of OnDriverInit.
  guarded("OnDriverInit.restoreValues", function()
    values:restoreValues()
  end)
  guarded("OnDriverInit.restoreBindings", function()
    bindings:restoreBindings()
  end)

  system = System:new()
  -- The session and the controller only log what their handlers raise.
  controller = Controller:new({
    onReady = function()
      guarded("onControllerReady", onControllerReady)
    end,
    onState = function(state, detail)
      guarded("onControllerState", function()
        onControllerState(state, detail)
      end)
    end,
  })
  for _, kind in ipairs({ ENC, DEC }) do
    for _, endpoint in ipairs(system:list(kind)) do
      guarded("OnDriverInit.attachEndpointBindings", function()
        attachEndpointBindings(kind, endpoint.id)
      end, endpointLabel(kind, endpoint.id))
    end
  end
end

function OnDriverLateInit()
  log:trace("OnDriverLateInit()")
  if not CheckMinimumVersion("Driver Status") then
    return
  end

  -- The router runs each handler in its own xpcall and reports its error, so the rest still run.
  for p, _ in pairs(Properties) do
    OnPropertyChanged(p)
  end

  -- Each step runs on its own, so polling, the connection and the license gate below still start.
  guarded("OnDriverLateInit.refreshConditionals", refreshConditionals)
  guarded("OnDriverLateInit.values", function()
    values:update("Controller Online", false, "BOOL")
    values:update("Offline Endpoints", system:offlineCount(), "NUMBER")
  end)
  -- Seeded silently from restored health, so an outage that spans a reload still
  -- ends with All Endpoints Online.
  anyOffline = system:offlineCount() > 0
  guarded("OnDriverLateInit.restoreAnnouncements", restoreAnnouncements)
  reportHeldErrors()

  --#ifndef DRIVERCENTRAL
  SetTimer("UpdateCheck", 30 * ONE_MINUTE, function()
    -- Only the leader (lowest device id) checks, so several instances don't each
    -- update the shared c4z.
    local isLeader = Select(getDriverIds(), 1) == C4:GetDeviceID()
    if isLeader and toboolean(Properties["Automatic Updates"]) then
      log:info("Checking for driver update (leader instance)")
      UpdateDrivers()
    end
  end, true)
  --#endif

  gInitialized = true
  setStatus("Ready")
  --#ifdef DRIVERCENTRAL
  -- Started before the first poll or connect, so a build without a product sends nothing.
  drivercentral:startGate(diagnostics:wrap(function(licensed)
    if licensed then
      log:info("License active; connecting to the controller")
      restartPolling()
      resuming = true
      restartController()
    else
      log:warn("No active license; disconnecting from the controller")
      CancelTimer("StatusPoll")
      CancelTimer("HealthCheck")
      controller:stop()
      stopWorkers()
      setStatus(drivercentral.UNLICENSED_STATUS)
    end
  end, "LicenseGate"))
  --#endif
  restartPolling()
  restartController()
end

--#ifdef DRIVERCENTRAL
OnDriverLateInit = diagnostics:wrapLateInit(OnDriverLateInit)
--#endif

function OnDriverDestroyed()
  log:trace("OnDriverDestroyed()")
  gInitialized = false
  if controller then
    controller:stop()
  end
  stopWorkers()
  KillAllTimers()
end

--------------------------------------------------------------------------------
-- Property handlers (OPC)
--------------------------------------------------------------------------------

function OPC.Driver_Status(_v)
  if not gInitialized then
    UpdateProperty("Driver Status", "Initializing", false)
  end
end

function OPC.Driver_Version(_v)
  C4:UpdateProperty("Driver Version", C4:GetDriverConfigInfo("version"))
end

function OPC.Log_Mode(v)
  log:setLogMode(v)
  CancelTimer("LogMode")
  if not log:isEnabled() then
    return
  end
  SetTimer("LogMode", 3 * ONE_HOUR, function()
    UpdateProperty("Log Mode", "Off", true)
  end)
end

function OPC.Log_Level(v)
  log:setLogLevel(v)
end

function OPC.Control_Method(v)
  local network = v ~= "Serial"
  local attribute = network and constants.SHOW_PROPERTY or constants.HIDE_PROPERTY
  C4:SetPropertyAttribs("IP Address", attribute)
  C4:SetPropertyAttribs("Port", attribute)
  if gInitialized then
    restartController()
  end
end

function OPC.IP_Address(_v)
  if gInitialized then
    restartController()
  end
end

function OPC.Port(_v)
  if gInitialized then
    restartController()
  end
end

function OPC.Serial_Pass_Through(_v)
  showSerialProperties()
end

function OPC.Poll_Interval_Seconds(_v)
  if gInitialized then
    restartPolling()
  end
end

function OPC.Automatic_Updates(propertyValue)
  log:trace("OPC.Automatic_Updates('%s')", propertyValue)
  if not gInitialized then
    return
  end
  updateSettings:share("Automatic Updates", propertyValue)
end

--#ifndef DRIVERCENTRAL
function OPC.Update_Channel(propertyValue)
  log:trace("OPC.Update_Channel('%s')", propertyValue)
  if not gInitialized then
    return
  end
  updateSettings:share("Update Channel", propertyValue)
end
--#endif

--- An update setting changed on another instance.
function EC.SET_UPDATE_SETTING(params)
  log:trace("EC.SET_UPDATE_SETTING(%s)", params)
  updateSettings:take(params)
end

--#ifdef DRIVERCENTRAL
--- Not logged: the value is the code.
function OPC.Support_Code(propertyValue)
  supportCode:enter(propertyValue)
end

--- Turns Cloud Monitoring on or off.
--- @param propertyValue string
function OPC.Cloud_Monitoring(propertyValue)
  diagnostics:setEnabled(propertyValue == "Enabled")
end

--- Prints a diagnostics report, and sends it while Cloud Monitoring is on.
function EC.DiagnosticsSnapshot()
  diagnostics:dumpSnapshot()
end
--#endif

--------------------------------------------------------------------------------
-- Programming command helpers
--------------------------------------------------------------------------------

--- Sends a command for programming and logs the outcome.
--- @param command string The command.
--- @param priority SessionPriority|nil The queue priority.
--- @param slow boolean|nil Whether the controller answers it once it has run (see Session:request()).
--- @return Deferred result The reply.
local function sendCommand(command, priority, slow)
  return controller:request(command, { priority = priority or NORMAL, slow = slow }):next(function(lines)
    log:debug("'%s' -> %s", command, lines)
    return lines
  end, function(err)
    log:warn("'%s' failed: %s", command, err)
    return reject(err)
  end)
end

--- Resolves an endpoint parameter, logging when it cannot.
--- @param tParams table The command parameters.
--- @param paramName string The parameter name.
--- @param expectedKind EndpointKind|nil The kind the command accepts, nil for either.
--- @return EndpointKind|nil kind The endpoint kind.
--- @return integer|nil id The endpoint id.
local function endpointParam(tParams, paramName, expectedKind)
  local kind, id = parseEndpointChoice(Select(tParams, paramName))
  if not kind or (expectedKind and kind ~= expectedKind) then
    log:warn("Unrecognized %s '%s'", string.lower(paramName), tostring(Select(tParams, paramName)))
    return nil, nil
  end
  return kind, id
end

--------------------------------------------------------------------------------
-- Programming command parameter lists (GCPL)
--------------------------------------------------------------------------------

function GCPL.Route(paramName)
  if paramName == "Decoder" then
    return ConcatLists({ "All Decoders" }, endpointChoices(DEC))
  elseif paramName == "Encoder" then
    return ConcatLists({ "No Source" }, endpointChoices(ENC))
  end
  return {}
end

--- Decoder-only commands.
local function decoderList(paramName)
  if paramName == "Decoder" then
    return endpointChoices(DEC)
  end
  return {}
end
GCPL.Decoder_Output = decoderList
GCPL.Decoder_Mute = decoderList
GCPL.Decoder_Resolution = decoderList
GCPL.Decoder_Mode = decoderList
GCPL.Decoder_On_Screen_ID = decoderList
GCPL.Display_Power = decoderList

--- Commands that take any endpoint.
local function endpointList(paramName)
  if paramName == "Endpoint" then
    return endpointChoices(nil)
  end
  return {}
end
GCPL.Send_CEC = endpointList
GCPL.Send_IR = endpointList
GCPL.Send_Serial = endpointList
GCPL.Set_Relay = endpointList
GCPL.Set_IO_Output = endpointList
GCPL.Identify_Endpoint = endpointList
GCPL.Reboot_Endpoint = endpointList

function GCPL.Copy_EDID(paramName)
  if paramName == "Encoder" then
    return endpointChoices(ENC)
  elseif paramName == "Decoder" then
    return endpointChoices(DEC)
  end
  return {}
end

function GCPL.Encoder_Audio_Input(paramName)
  if paramName == "Encoder" then
    return endpointChoices(ENC)
  end
  return {}
end

--------------------------------------------------------------------------------
-- Command handlers (EC)
--------------------------------------------------------------------------------

function EC.Route(tParams)
  local decoderChoice = Select(tParams, "Decoder")
  local decoder
  if decoderChoice == "All Decoders" then
    decoder = 0
  else
    local _, id = endpointParam(tParams, "Decoder", DEC)
    decoder = id
  end
  local encoder
  if Select(tParams, "Encoder") == "No Source" then
    encoder = 0
  else
    local _, id = endpointParam(tParams, "Encoder", ENC)
    encoder = id
  end
  local signals = SIGNAL_CHOICES[Select(tParams, "Signal") or "Video and Audio"]
  if not decoder or not encoder or not signals then
    return
  end
  local routes = {}
  for _, signal in ipairs(signals) do
    routes[signal] = encoder
  end
  routeDecoder(decoder, routes)
end

function EC.Decoder_Output(tParams)
  local _, id = endpointParam(tParams, "Decoder", DEC)
  if id then
    setDecoderOutput(id, Select(tParams, "State") ~= "Off")
  end
end

function EC.Decoder_Mute(tParams)
  local _, id = endpointParam(tParams, "Decoder", DEC)
  if id then
    sendCommand(Protocol.decoderMute(id, Select(tParams, "State") == "On"), URGENT)
  end
end

function EC.Decoder_Resolution(tParams)
  local _, id = endpointParam(tParams, "Decoder", DEC)
  local resolution = Select(tParams, "Resolution")
  for code, name in ipairs(Protocol.RESOLUTIONS) do
    if id and name == resolution then
      sendCommand(Protocol.decoderResolution(id, code - 1))
      return
    end
  end
end

function EC.Decoder_Mode(tParams)
  local _, id = endpointParam(tParams, "Decoder", DEC)
  if id then
    local videoWall = Select(tParams, "Mode") == "Video Wall"
    sendCommand(Protocol.decoderMode(id, videoWall)):next(function()
      -- Room selections leave video-wall decoders alone; that must hold before the next poll.
      system:noteMode(id, videoWall and "VW" or "MX")
      wantDetail(DEC, id)
    end, function()
      -- sendCommand logged it; the decoder keeps its mode.
    end)
  end
end

function EC.Decoder_On_Screen_ID(tParams)
  local _, id = endpointParam(tParams, "Decoder", DEC)
  if id then
    sendCommand(Protocol.decoderOsd(id, Select(tParams, "State") == "On"))
  end
end

function EC.Display_Power(tParams)
  local _, id = endpointParam(tParams, "Decoder", DEC)
  if id then
    local frame = Select(tParams, "State") == "Off" and CEC_DISPLAY_OFF or CEC_DISPLAY_ON
    sendCommand(Protocol.cecSend(DEC, id, frame), URGENT)
  end
end

function EC.Send_CEC(tParams)
  local kind, id = endpointParam(tParams, "Endpoint")
  local bytes = Protocol.fromHex(Select(tParams, "Hex Bytes"))
  if not kind then
    return
  elseif not bytes then
    log:warn("Send CEC: '%s' is not hex", tostring(Select(tParams, "Hex Bytes")))
    return
  end
  sendCommand(Protocol.cecSend(kind, id, Protocol.toHexBytes(bytes)), HIGH)
end

function EC.Send_IR(tParams)
  local kind, id = endpointParam(tParams, "Endpoint")
  local words, err = Protocol.normalizePronto(Select(tParams, "Pronto Code"))
  if not kind then
    return
  elseif not words then
    log:warn("Send IR: %s", err)
    return
  end
  sendCommand(Protocol.irSend(kind, id, words), HIGH, true)
end

function EC.Send_Serial(tParams)
  local kind, id = endpointParam(tParams, "Endpoint")
  if not kind then
    return
  end
  local text = Select(tParams, "Data") or ""
  local bytes
  if Select(tParams, "Format") == "Hex" then
    bytes = Protocol.fromHex(text)
    if not bytes then
      log:warn("Send Serial: '%s' is not hex", text)
      return
    end
  else
    bytes = Protocol.unescape(text)
  end
  if bytes == "" then
    log:warn("Send Serial: nothing to send from '%s'", text)
    return
  end
  local port = serialPortOf(kind, id)
  if port then
    -- The port's own turns, so a driver bound to it keeps getting what its device sends.
    port:send(bytes)
    return
  end
  for _, command in ipairs(Protocol.sendGuestHex(kind, id, bytes)) do
    sendCommand(command, HIGH)
  end
end

function EC.Set_Relay(tParams)
  local kind, id = endpointParam(tParams, "Endpoint")
  local relay = tointeger(Select(tParams, "Relay"))
  if kind and relay then
    sendCommand(Protocol.relay(kind, id, relay, Select(tParams, "State") == "Closed"))
  end
end

function EC.Set_IO_Output(tParams)
  local kind, id = endpointParam(tParams, "Endpoint")
  local pin = tointeger(Select(tParams, "IO"))
  if kind and pin then
    sendCommand(Protocol.ioOutput(kind, id, pin, Select(tParams, "Level") == "High"))
  end
end

function EC.Set_Controller_GPIO(tParams)
  local gpio = tointeger(Select(tParams, "GPIO"))
  if gpio then
    sendCommand(Protocol.gpioLevel(gpio, Select(tParams, "Level") == "High"))
  end
end

function EC.Identify_Endpoint(tParams)
  local kind, id = endpointParam(tParams, "Endpoint")
  if kind then
    sendCommand(Protocol.identify(kind, id))
  end
end

function EC.Reboot_Endpoint(tParams)
  local kind, id = endpointParam(tParams, "Endpoint")
  if not kind then
    return
  end
  sendCommand(Protocol.reboot(kind, id)):next(function()
    log:info(
      "Rebooting %s; holding back its offline events for %d minutes",
      endpointLabel(kind, id),
      REBOOT_GRACE_S / 60
    )
    quietUntil[System.key(kind, id)] = os.time() + REBOOT_GRACE_S
  end, function()
    -- sendCommand logged it; with no reboot there is no grace to hold.
  end)
end

function EC.Copy_EDID(tParams)
  local _, encoder = endpointParam(tParams, "Encoder", ENC)
  local _, decoder = endpointParam(tParams, "Decoder", DEC)
  if encoder and decoder then
    sendCommand(Protocol.edidCopy(encoder, decoder))
  end
end

function EC.Encoder_Audio_Input(tParams)
  local _, id = endpointParam(tParams, "Encoder", ENC)
  if id then
    sendCommand(Protocol.encoderAudioInput(id, Select(tParams, "Input") == "Analog"))
  end
end

function EC.Apply_Video_Wall_Preset(tParams)
  local wall, preset = tointeger(Select(tParams, "Wall")), tointeger(Select(tParams, "Preset"))
  if wall and preset then
    sendCommand(Protocol.applyWallPreset(wall, preset)):next(function()
      -- Which decoders it put in the wall, and on what source, only a status says.
      poll()
    end, function() end)
  end
end

function EC.Save_Routing_Preset(tParams)
  local preset = tointeger(Select(tParams, "Preset"))
  if not preset then
    return
  end
  local routes = {}
  for _, endpoint in ipairs(system:list(DEC)) do
    local planned = plannedRoutes(endpoint.id)
    routes[tostring(endpoint.id)] = { video = planned.source, audio = planned.audioSource }
  end
  local presets = persist:get(constants.PRESETS_PERSIST_KEY, {}) or {}
  presets[tostring(preset)] = routes
  persist:set(constants.PRESETS_PERSIST_KEY, presets)
  log:info("Saved routing preset %d (%d decoders)", preset, TableLength(routes))
end

function EC.Recall_Routing_Preset(tParams)
  local preset = tointeger(Select(tParams, "Preset"))
  local routes = preset and Select(persist:get(constants.PRESETS_PERSIST_KEY, {}), tostring(preset))
  if not routes then
    log:warn("Routing preset %s has not been saved", tostring(preset))
    return
  end
  local jobs = {}
  for decoder, route in pairs(routes) do
    local id = tointeger(decoder)
    if id then
      jobs[#jobs + 1] = {
        decoder = id,
        routes = { [Protocol.Signal.VIDEO] = route.video, [Protocol.Signal.AUDIO] = route.audio },
      }
    end
  end
  table.sort(jobs, function(a, b)
    return a.decoder < b.decoder
  end)
  routeInTurn(jobs)
end

function EC.Send_Raw_Command(tParams)
  local command = tostring(Select(tParams, "Command") or ""):gsub("[\r\n]", ""):match("^%s*(.-)%s*$")
  if command == "" then
    return
  end
  if Protocol.isDenied(command) then
    log:warn(
      "Refusing '%s': it resets, re-addresses, or disconnects the system, or enters or leaves serial guest mode",
      command
    )
    return
  end
  controller:request(command, { priority = NORMAL }):next(function(lines)
    log:print("%s ->\n%s", command, table.concat(lines, "\n"))
  end, function(err)
    log:print("%s -> [ERROR] %s", command, err)
  end)
end

function EC.Refresh_Status(_tParams)
  log:info("Refreshing status")
  detailsDue = true
  poll()
end

function EC.Reconnect(_tParams)
  log:info("Reconnect requested")
  restartController()
end

function EC.Print_Endpoint_Report(_tParams)
  local now = os.time()
  local lines = {
    string.format(
      "ToVi controller %s, firmware %s, %s",
      tostring(system.hostname or "?"),
      tostring(system.firmware or "?"),
      wasConnected and "connected" or "not connected"
    ),
  }
  for _, kind in ipairs({ ENC, DEC }) do
    for _, endpoint in ipairs(system:list(kind)) do
      local state = endpoint.online and "online"
        or string.format("OFFLINE %d min", System.offlineMinutes(endpoint, now))
      local function seen(value)
        return endpoint.online and (value and "yes" or "no") or "?"
      end
      local extra
      if kind == ENC then
        extra = "signal " .. seen(endpoint.signal)
      else
        extra = string.format(
          "display %s, video from %s, audio from %s, mode %s",
          seen(endpoint.hdmi),
          tostring(endpoint.source or "?"),
          tostring(endpoint.audioSource or "?"),
          tostring(endpoint.mode or "?")
        )
      end
      lines[#lines + 1] = string.format(
        "  %-40s %-14s %-15s %-10s %s%s",
        endpointChoice(endpoint),
        tostring(endpoint.type or "?"),
        tostring(endpoint.ip or "?"),
        tostring(endpoint.version or "?"),
        state .. ", " .. extra,
        endpoint.present and "" or " (missing from the controller)"
      )
    end
  end
  -- Endpoint names come from the controller and may contain "%".
  log:print("%s", table.concat(lines, "\n"))
end

function EC.Remove_Missing_Endpoints(tParams)
  if Select(tParams, "Are You Sure?") ~= "Yes" then
    return
  end
  for _, kind in ipairs({ ENC, DEC }) do
    for _, endpoint in ipairs(system:list(kind)) do
      if not endpoint.present then
        log:info("Removing %s", endpointLabel(kind, endpoint.id))
        detachEndpointBindings(kind, endpoint.id)
        system:remove(kind, endpoint.id)
        withdrawAll(kind, endpoint.id)
        local key = System.key(kind, endpoint.id)
        heldOffline[key], quietUntil[key] = nil, nil
        if eventEndpoint and eventEndpoint.kind == kind and eventEndpoint.id == endpoint.id then
          eventEndpoint = nil
        end
      end
    end
  end
  refreshConditionals()
  updateSummary()
  saveState()
end

--- Settings a reset returns to their driver.xml defaults. The connection (Control Method, IP Address, Port) and the
--- update settings, which every item of the driver shares, stay as they are.
local RESET_PROPERTY_VALUES = {
  ["Log Level"] = "3 - Info",
  ["Log Mode"] = "Off",
  --#ifdef DRIVERCENTRAL
  ["Cloud Monitoring"] = "Enabled",
  --#endif
  ["Audio Follows Video"] = "Yes",
  ["USB Follows Video"] = "No",
  ["IR Follows Video"] = "No",
  ["RS-232 Follows Video"] = "No",
  ["CEC Follows Video"] = "No",
  ["Room Off Action"] = "Turn Off Decoder Output",
  ["Poll Interval (Seconds)"] = "10",
  ["Offline Alert (Minutes)"] = "5",
  ["Offline Alert Repeat (Minutes)"] = "0",
  ["Honor IR Repeat Count"] = "Yes",
  ["Serial Pass-Through"] = "Two-Way",
  ["Serial Reply Wait (Milliseconds)"] = "1000",
}

function EC.Reset_Driver(tParams)
  if Select(tParams, "Are You Sure?") ~= "Yes" then
    return
  end
  log:print("Resetting driver")
  -- Before the stop, so a stopped driver's state callback writes why it stays down over it.
  setStatus("Reset - Reconnecting...")
  controller:stop()
  stopWorkers()
  irEmitters, serialPorts = {}, {}
  CancelTimer("Registration")
  registrationQueue, registrationQueued = {}, {}
  resetAnnouncements()
  bindings:reset()
  values:reset()
  conditionals:reset()
  registeredLists = {}
  system:reset()
  persist:delete(constants.PRESETS_PERSIST_KEY)
  reportedRoutes, outputTurnedOff, quietUntil, detailSweep = {}, {}, {}, {}
  routePlans, routeClaims = {}, {}
  detailWanted, detailWantedKeys, detailFetching = {}, {}, false
  heldOffline = {}
  anyOffline = false
  wasConnected = false
  values:update("Controller Online", false, "BOOL")
  values:update("Offline Endpoints", 0, "NUMBER")
  refreshConditionals()
  for name, value in pairs(RESET_PROPERTY_VALUES) do
    UpdateProperty(name, value, true)
  end
  UpdateProperty("Controller Firmware", "--")
  showSerialProperties()
  UpdateProperty("Endpoints", "--")
  restartController()
end

--#ifndef DRIVERCENTRAL
function EC.Update_Drivers(_tParams)
  log:trace("EC.Update_Drivers()")
  log:print("Updating drivers")
  UpdateDrivers(true)
end
--#endif
