-- What the driver knows about the ToVi system: every registered encoder and
-- decoder, their health, and their routes, built from polled status blocks.
--
-- The controller reports no change of its own, so health comes from TOV GET STATUS:
-- NET for reachability, Sig for an encoder's input, HDMI for a decoder's display. Each
-- apply*() call returns the transitions it saw, and the driver turns those into
-- events and proxy notifications. Rules that keep programming sane:
--
--  * Offline is debounced: an endpoint must read offline (or vanish from the
--    table) on OFFLINE_POLLS consecutive polls before it is reported offline, so
--    one dropped reply never fires an "Offline" event. A reading taken between
--    polls is not one of them. Online is immediate.
--  * Every endpoint that was online going offline in one reading is the controller's
--    own network going away, or coming back: it lists them all offline until it has
--    found them again. None is reported offline until ALL_DROPPED_HOLD_S has passed.
--  * An offline endpoint's row keeps the signal or display it last had, or says
--    none after the controller restarts, so those are read only while it is online.
--  * The first sighting of an endpoint seeds its state silently. Health survives
--    driver reloads in persistent storage, so a reload neither announces devices
--    that never went anywhere nor restarts an offline timer.
--  * The offline alert (the "offline for N minutes" trigger for power-cycling a
--    PoE port) fires once when the threshold passes and then, if a repeat interval
--    is set, again at each interval until the endpoint comes back.
--  * Applying a poll, a health check, or a detail block writes nothing to
--    storage: the driver calls save() once the poll, the check, or a whole
--    detail sweep has been applied, and save() writes only when a persisted
--    field changed. A quiet poll writes nothing.

local log = require("lib.logging")
local persist = require("lib.persist")
local Protocol = require("tovi.protocol")

require("lib.utils")

--- Consecutive offline readings before an endpoint is reported offline.
local OFFLINE_POLLS = 2

--- How long after every endpoint dropped at once none is reported offline, in seconds.
--- Firmware 1.10.01 had found its endpoints 15 s after its network was back.
local ALL_DROPPED_HOLD_S = 15

--- How long after a route the controller can list the decoder's old sources again.
--- 11 s was the longest seen.
local ROUTE_SETTLE_S = 15

--- Persist key for endpoint health and identity.
local ENDPOINTS_PERSIST_KEY = "Endpoints"

--- @class Endpoint
--- @field kind EndpointKind "ENC" or "DEC".
--- @field id integer Endpoint id.
--- @field present boolean Whether the last status listed the endpoint.
--- @field online boolean Reported online state (debounced).
--- @field misses integer Consecutive polls that read it offline.
--- @field missedSince integer|nil os.time() of the first offline reading, while still reported online.
--- @field offlineSince integer|nil os.time() when the endpoint went offline.
--- @field alerts integer Offline alerts fired during the current outage.
--- @field lastAlert integer|nil os.time() of the last offline alert.
--- @field type string|nil Product type.
--- @field ip string|nil IP address.
--- @field name string|nil Name from the endpoint's own status.
--- @field version string|nil Endpoint firmware.
--- @field signal boolean|nil Encoder: input signal present.
--- @field hdmi boolean|nil Decoder: display connected.
--- @field route integer|nil Decoder: its whole route, the From column, which a signal with no pin of its own follows (0 = none).
--- @field pins EndpointRoutes|nil Decoder: the encoder each signal is pinned to, its >>Fix row (0 = none).
--- @field selected EndpointRoutes|nil Decoder: the encoder each signal comes from (0 = none).
--- @field settlesAt integer|nil Decoder: os.time() when its >>Sel row can be trusted after the driver's last route.
--- @field unsettled boolean|nil Decoder: a >>Sel row was not believed, so the detail is wanted once it settles.
--- @field source integer|nil Decoder: encoder id the video comes from (0 = none).
--- @field audioSource integer|nil Decoder: encoder id the audio comes from (0 = none).
--- @field mode string|nil Decoder: "MX" or "VW".
--- @field videoOutput boolean|nil Decoder: HDMI output enabled.
--- @field guestEnabled boolean|nil Whether the RS-232 port is set GUEST ON, as for a bound serial driver.
--- @field fresh boolean|nil Restored from storage and not yet polled.

--- @class SystemChange
--- @field type string "added", "online", "offline", "signal", "display", "route", "source", "audio", "name", or "mode".
--- @field kind EndpointKind The endpoint kind.
--- @field id integer The endpoint id.
--- @field value any The new value, where the change has one.

--- Fields persisted per endpoint; live readings (routes, signal) are re-read on
--- the first poll and do not need to survive a reload.
local PERSISTED_FIELDS = {
  "kind",
  "id",
  "online",
  "offlineSince",
  "alerts",
  "lastAlert",
  "type",
  "name",
  "version",
}

--- @class System
--- @field _endpoints table<string, Endpoint> Endpoints by key ("ENC:2").
--- @field _saved table<string, table> The persisted fields as last written or restored.
--- @field _allDropped boolean Whether the last reading had every online endpoint offline.
--- @field _droppedSince integer|nil os.time() of the first of the last such readings in a row.
--- @field firmware string|nil Controller firmware.
--- @field hostname string|nil Controller host name.
local System = {}
System.__index = System

--- Builds the key an endpoint is stored under.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @return string key The key.
function System.key(kind, id)
  return kind .. ":" .. tostring(id)
end

--- Kinds in the order a status block lists them.
local KIND_ORDER = { [Protocol.Kind.ENCODER] = 1, [Protocol.Kind.DECODER] = 2 }

--- Orders endpoints as a status block lists them: encoders, then decoders, each by number.
--- @param a Endpoint
--- @param b Endpoint
--- @return boolean before Whether a comes first.
local function inStatusOrder(a, b)
  if a.kind ~= b.kind then
    return KIND_ORDER[a.kind] < KIND_ORDER[b.kind]
  end
  return a.id < b.id
end

--- Creates the system model and restores persisted endpoints.
--- @return System system A new system model.
function System:new()
  local instance = setmetatable({}, self)
  instance._endpoints = {}
  instance._allDropped = false
  for key, saved in pairs(persist:get(ENDPOINTS_PERSIST_KEY, {}) or {}) do
    if type(saved) == "table" and saved.kind and tonumber(saved.id) then
      local endpoint = TableDeepCopy(saved)
      endpoint.id = tonumber(saved.id)
      endpoint.present = false
      endpoint.misses = 0
      endpoint.alerts = tonumber(saved.alerts) or 0
      -- Live readings are not persisted; the first poll re-reads them silently.
      endpoint.fresh = true
      instance._endpoints[key] = endpoint
    end
  end
  instance._saved = instance:_records()
  return instance
end

--- The persisted fields of every endpoint.
--- @private
--- @return table<string, table> records Records by endpoint key.
function System:_records()
  local records = {}
  for key, endpoint in pairs(self._endpoints) do
    local record = {}
    for _, field in ipairs(PERSISTED_FIELDS) do
      record[field] = endpoint[field]
    end
    records[key] = record
  end
  return records
end

--- Whether two sets of records hold the same persisted fields.
--- @param a table<string, table> Records by endpoint key.
--- @param b table<string, table> Records by endpoint key.
--- @return boolean same True if no field differs.
local function sameRecords(a, b)
  for key, record in pairs(a) do
    local other = b[key]
    if not other then
      return false
    end
    for _, field in ipairs(PERSISTED_FIELDS) do
      if record[field] ~= other[field] then
        return false
      end
    end
  end
  for key in pairs(b) do
    if not a[key] then
      return false
    end
  end
  return true
end

--- Saves endpoint identity and health, if any of it changed since the last save.
--- @return boolean saved Whether storage was written.
function System:save()
  local records = self:_records()
  if sameRecords(records, self._saved) then
    return false
  end
  persist:set(ENDPOINTS_PERSIST_KEY, not IsEmpty(records) and records or nil)
  self._saved = records
  return true
end

--- Looks up an endpoint.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @return Endpoint|nil endpoint The endpoint, or nil if it was never seen.
function System:get(kind, id)
  return self._endpoints[System.key(kind, id)]
end

--- Whether the last status listed an endpoint online. One that read offline too few
--- times to be reported so is not reachable.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @return boolean reachable
function System:isReachable(kind, id)
  local endpoint = self:get(kind, id)
  return endpoint ~= nil and endpoint.online and endpoint.missedSince == nil
end

--- Lists endpoints of one kind, ordered by id.
--- @param kind EndpointKind The endpoint kind.
--- @return Endpoint[] endpoints The endpoints.
function System:list(kind)
  local list = {}
  for _, endpoint in pairs(self._endpoints) do
    if endpoint.kind == kind then
      list[#list + 1] = endpoint
    end
  end
  table.sort(list, function(a, b)
    return a.id < b.id
  end)
  return list
end

--- Counts endpoints that are known but currently reported offline.
--- @return integer offline The count.
function System:offlineCount()
  local offline = 0
  for _, endpoint in pairs(self._endpoints) do
    if not endpoint.online then
      offline = offline + 1
    end
  end
  return offline
end

--- Forgets an endpoint. The caller saves.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
function System:remove(kind, id)
  self._endpoints[System.key(kind, id)] = nil
end

--- Forgets everything.
function System:reset()
  self._endpoints = {}
  self.firmware, self.hostname = nil, nil
  self:save()
end

--- Whole minutes an endpoint has been offline.
--- @param endpoint Endpoint The endpoint.
--- @param now integer Current os.time().
--- @return integer minutes 0 when online.
function System.offlineMinutes(endpoint, now)
  if endpoint.online or not endpoint.offlineSince then
    return 0
  end
  return math.max(0, math.floor((now - endpoint.offlineSince) / 60))
end

--- @private
--- @param changes SystemChange[] Change list to append to.
--- @param endpoint Endpoint The endpoint.
--- @param field string The field to update.
--- @param value any The new value.
--- @param changeType string Change type to report when the value changes.
--- @param quiet boolean True when the reading is not a transition (first sighting, or restored).
local function track(changes, endpoint, field, value, changeType, quiet)
  if value == nil or endpoint[field] == value then
    return
  end
  endpoint[field] = value
  if not quiet then
    changes[#changes + 1] = { type = changeType, kind = endpoint.kind, id = endpoint.id, value = value }
  end
end

--- @private
--- @param endpoint Endpoint The endpoint.
--- @param reachable boolean Whether this poll read the endpoint as reachable.
--- @param now integer Current os.time().
--- @param changes SystemChange[] Change list to append to.
--- @param extra boolean|nil True for a reading between polls.
function System:_reach(endpoint, reachable, now, changes, extra)
  if reachable then
    endpoint.misses = 0
    endpoint.missedSince = nil
    if not endpoint.online then
      endpoint.online = true
      endpoint.offlineSince = nil
      endpoint.alerts = 0
      endpoint.lastAlert = nil
      changes[#changes + 1] = { type = "online", kind = endpoint.kind, id = endpoint.id, value = true }
    end
    return
  end
  if not extra then
    endpoint.misses = endpoint.misses + 1
  end
  if endpoint.online then
    -- The outage started at the first missed poll, not the confirming one.
    endpoint.missedSince = endpoint.missedSince or now
    -- os.time() can step back, and a hold must not last until it catches up. Nor can
    -- an endpoint be held for longer because the others drop again and again.
    local age = self._droppedSince and now - self._droppedSince
    local held = age and age >= 0 and age <= ALL_DROPPED_HOLD_S and now - endpoint.missedSince <= ALL_DROPPED_HOLD_S
    if endpoint.misses >= OFFLINE_POLLS and not held then
      endpoint.online = false
      endpoint.offlineSince = endpoint.missedSince
      endpoint.missedSince = nil
      changes[#changes + 1] = { type = "offline", kind = endpoint.kind, id = endpoint.id, value = false }
    end
  elseif not endpoint.offlineSince then
    endpoint.offlineSince = now
  end
end

--- Notes whether every endpoint that was online drops in one reading.
--- @private
--- @param status SystemStatus The reading.
--- @param now integer Current os.time().
function System:_noteAllDropped(status, now)
  local dropped = false
  for _, endpoint in pairs(self._endpoints) do
    if endpoint.online then
      local rows = endpoint.kind == Protocol.Kind.ENCODER and status.encoders or status.decoders
      local row = rows[endpoint.id]
      if row and row.online ~= false then
        self._allDropped = false
        return
      end
      dropped = true
    end
  end
  if dropped and not self._allDropped then
    self._droppedSince = now
  end
  self._allDropped = dropped
end

--- Applies a TOV GET STATUS block.
--- @param status SystemStatus The parsed status.
--- @param now integer Current os.time().
--- @param extra boolean|nil True for a reading between polls. It can start the clock on
--- an outage, but does not count toward reporting one.
--- @return SystemChange[] changes What changed, in a stable order.
function System:applyStatus(status, now, extra)
  local changes = {}
  self.firmware = status.firmware or self.firmware
  self.hostname = status.hostname or self.hostname
  self:_noteAllDropped(status, now)
  local seen = {}
  local kinds = {
    { kind = Protocol.Kind.ENCODER, rows = status.encoders },
    { kind = Protocol.Kind.DECODER, rows = status.decoders },
  }
  for _, group in ipairs(kinds) do
    local ids = TableKeys(group.rows)
    table.sort(ids)
    for _, id in ipairs(ids) do
      local row = group.rows[id]
      local key = System.key(group.kind, id)
      seen[key] = true
      local endpoint = self._endpoints[key]
      local seeding = false
      if not endpoint then
        seeding = true
        endpoint = {
          kind = group.kind,
          id = id,
          present = true,
          online = row.online ~= false,
          misses = 0,
          alerts = 0,
          offlineSince = row.online == false and now or nil,
        }
        self._endpoints[key] = endpoint
        changes[#changes + 1] = { type = "added", kind = group.kind, id = id }
      end
      endpoint.present = true
      endpoint.type = row.type or endpoint.type
      endpoint.ip = row.ip or endpoint.ip
      if not seeding then
        self:_reach(endpoint, row.online ~= false, now, changes, extra)
      end
      -- What a restored endpoint read before the reload was not saved, so its first
      -- reading is not a transition. Nor is the first of its signal or its display.
      local quiet = seeding or endpoint.fresh == true
      endpoint.fresh = nil
      local reached = row.online ~= false
      if group.kind == Protocol.Kind.ENCODER then
        if reached then
          track(changes, endpoint, "signal", row.signal, "signal", endpoint.signal == nil)
        end
      else
        if reached then
          track(changes, endpoint, "hdmi", row.hdmi, "display", endpoint.hdmi == nil)
        end
        -- Not the video source: a signal pinned on its own does not follow it. A change calls for the
        -- decoder's detail, which has the sources in effect.
        track(changes, endpoint, "route", row.source, "route", quiet)
        if endpoint.unsettled and now >= endpoint.settlesAt then
          endpoint.unsettled = nil
          changes[#changes + 1] = { type = "route", kind = group.kind, id = id, value = row.source }
        end
        track(changes, endpoint, "mode", row.mode, "mode", quiet)
      end
    end
  end
  -- An endpoint missing from the table counts as an offline reading.
  local missing = {}
  for key, endpoint in pairs(self._endpoints) do
    if not seen[key] then
      missing[#missing + 1] = endpoint
    end
  end
  table.sort(missing, inStatusOrder)
  for _, endpoint in ipairs(missing) do
    endpoint.present = false
    self:_reach(endpoint, false, now, changes, extra)
  end
  return changes
end

--- Works out the encoder each of a decoder's signals comes from. For some seconds
--- after a route the controller can put the old source back in >>Sel, but not in
--- >>Fix. So a pinned signal is read from its pin, and one that still has no pin
--- keeps the source the driver's own route gave it until the row settles. In a
--- video wall pins do not count: every signal comes from the wall's source.
--- @param endpoint Endpoint The decoder.
--- @param detail EndpointDetail Its parsed detail, with a >>Sel row.
--- @param now integer Current os.time().
--- @return EndpointRoutes sources The encoder each signal comes from (0 = none).
local function sourcesInEffect(endpoint, detail, now)
  if detail.mode == "VW" or not detail.fixed then
    return detail.selected
  end
  local settling = endpoint.settlesAt ~= nil and now < endpoint.settlesAt
  local pins, selected = endpoint.pins or {}, endpoint.selected or {}
  local sources = {}
  for field, listed in pairs(detail.selected) do
    local pin = detail.fixed[field] or 0
    if pin ~= 0 then
      sources[field] = pin
    elseif settling and pins[field] == 0 and selected[field] and selected[field] ~= listed then
      sources[field] = selected[field]
      endpoint.unsettled = true
    else
      sources[field] = listed
    end
  end
  return sources
end

--- Applies a TOV GET ENC|DEC n STATUS block.
--- @param kind EndpointKind The endpoint kind the block describes.
--- @param details table<integer, EndpointDetail> The parsed block.
--- @param now integer Current os.time().
--- @return SystemChange[] changes What changed.
function System:applyDetail(kind, details, now)
  local changes = {}
  for id, detail in pairs(details) do
    local endpoint = self:get(kind, id)
    if endpoint then
      track(changes, endpoint, "name", detail.name, "name", false)
      endpoint.version = detail.version or endpoint.version
      if detail.guestEnabled ~= nil then
        endpoint.guestEnabled = detail.guestEnabled
      end
      if kind == Protocol.Kind.DECODER then
        if detail.selected then
          endpoint.selected = sourcesInEffect(endpoint, detail, now)
          endpoint.pins = detail.fixed or endpoint.pins
          -- Routes are always reported, after a reload too. The AV switch proxy keeps each output's input and
          -- fires its route event only on a change, so an unchanged report is silent; if a controller boot
          -- clears the proxy, this is how it learns the routes again.
          track(changes, endpoint, "source", endpoint.selected.video, "source", false)
          track(changes, endpoint, "audioSource", endpoint.selected.audio, "audio", false)
        end
        endpoint.videoOutput = detail.videoOutput
      end
    else
      log:debug("Detail for unknown endpoint %s %s", kind, id)
    end
  end
  return changes
end

--- @class DecoderRoutes
--- @field route integer|nil The whole route (0 = none).
--- @field pins EndpointRoutes|nil The encoder each signal is pinned to (0 = none).
--- @field selected EndpointRoutes|nil The encoder in effect for each signal (0 = none).
--- @field source integer|nil The encoder in effect for video.
--- @field audioSource integer|nil The encoder in effect for audio.

--- Applies a route to a decoder's routes. A signal routed to an encoder is pinned
--- to it, and one routed to encoder 0 is unpinned and follows the whole route. ALL
--- sets the whole route, which every signal with no pin follows.
--- @param routes DecoderRoutes The routes, changed in place.
--- @param signal Signal The routed signal.
--- @param encoder integer The encoder id (0 = none).
function System.applyRoute(routes, signal, encoder)
  -- Until the decoder's detail has been read, it is taken to have no pins, and
  -- what is noted here is the sources alone.
  local pins, selected = routes.pins or {}, routes.selected or {}
  if signal == Protocol.Signal.ALL then
    routes.route = encoder
    for _, field in pairs(Protocol.SignalField) do
      if (pins[field] or 0) == 0 then
        selected[field] = encoder
      end
    end
  else
    local field = Protocol.SignalField[signal]
    pins[field] = encoder
    selected[field] = encoder ~= 0 and encoder or routes.route
  end
  routes.source = selected.video or routes.source
  routes.audioSource = selected.audio or routes.audioSource
end

--- Records a route the driver just made, so the next reading does not report it
--- as a change. The decoder's next detail block has the sources in effect.
--- @param decoder integer The decoder id.
--- @param signal Signal The routed signal.
--- @param encoder integer The encoder id (0 = none).
--- @param now integer Current os.time().
function System:noteRoute(decoder, signal, encoder, now)
  local endpoint = self:get(Protocol.Kind.DECODER, decoder)
  if endpoint then
    System.applyRoute(endpoint, signal, encoder)
    endpoint.settlesAt = now + ROUTE_SETTLE_S
  end
end

--- Records a decoder output state the driver just set, so routing sees it before
--- the next detail read.
--- @param decoder integer The decoder id.
--- @param on boolean Whether the output is on.
function System:noteOutput(decoder, on)
  local endpoint = self:get(Protocol.Kind.DECODER, decoder)
  if endpoint then
    endpoint.videoOutput = on
  end
end

--- Records that the driver set an endpoint's RS-232 port GUEST ON, so routing
--- sees it before the next detail read.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
function System:noteGuest(kind, id)
  local endpoint = self:get(kind, id)
  if endpoint then
    endpoint.guestEnabled = true
  end
end

--- Records a decoder mode the driver just set, so routing sees it before the
--- next poll.
--- @param decoder integer The decoder id.
--- @param mode string "MX" (matrix) or "VW" (video wall).
function System:noteMode(decoder, mode)
  local endpoint = self:get(Protocol.Kind.DECODER, decoder)
  if endpoint then
    endpoint.mode = mode
  end
end

--- Forgets offline readings that have not yet been confirmed. Two readings only
--- make an outage when they are consecutive polls of one connection; across a
--- gap in polling they would backdate it by the length of the gap.
function System:restartDebounce()
  self._allDropped = false
  for _, endpoint in pairs(self._endpoints) do
    endpoint.misses = 0
    endpoint.missedSince = nil
  end
end

--- Finds endpoints whose offline alert is due, and counts those alerts as sent.
--- @param now integer Current os.time().
--- @param thresholdS integer Offline duration before the first alert.
--- @param repeatS integer Interval between repeat alerts; 0 disables repeats.
--- @param held (fun(endpoint: Endpoint): boolean)|nil Returns true for an endpoint whose
--- alert is being held back; it is left out, and its alert stays due.
--- @return Endpoint[] due Endpoints to alert, encoders then decoders, each by number.
function System:dueAlerts(now, thresholdS, repeatS, held)
  local due = {}
  for _, endpoint in pairs(self._endpoints) do
    if
      endpoint.misses >= OFFLINE_POLLS
      and not endpoint.online
      and endpoint.offlineSince
      and not (held and held(endpoint))
    then
      local offlineFor = now - endpoint.offlineSince
      if endpoint.alerts == 0 then
        if offlineFor >= thresholdS then
          due[#due + 1] = endpoint
        end
      elseif repeatS > 0 and endpoint.lastAlert and now - endpoint.lastAlert >= repeatS then
        due[#due + 1] = endpoint
      end
    end
  end
  table.sort(due, inStatusOrder)
  for _, endpoint in ipairs(due) do
    endpoint.alerts = endpoint.alerts + 1
    endpoint.lastAlert = now
  end
  return due
end

return System
