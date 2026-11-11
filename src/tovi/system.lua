-- What the driver knows about the ToVi system: every registered encoder and
-- decoder, their health, and their routes, built from polled status blocks.
--
-- The controller pushes nothing, so health comes from TOV GET STATUS: NET for
-- reachability, Sig for an encoder's input, HDMI for a decoder's display. Each
-- apply*() call returns the transitions it saw, and the driver turns those into
-- events and proxy notifications. Rules that keep programming sane:
--
--  * Offline is debounced: an endpoint must read offline (or vanish from the
--    table) on OFFLINE_POLLS consecutive polls before it is reported offline, so
--    one dropped reply never fires an "Offline" event. Online is immediate.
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

--- Persist key for endpoint health and identity.
local ENDPOINTS_PERSIST_KEY = "Endpoints"

--- @class Endpoint
--- @field kind EndpointKind "ENC" or "DEC".
--- @field id integer Endpoint id.
--- @field present boolean Whether the last status listed the endpoint.
--- @field online boolean Reported online state (debounced).
--- @field misses integer Consecutive offline readings.
--- @field missedSince integer|nil os.time() of the first of those readings, while still reported online.
--- @field offlineSince integer|nil os.time() when the endpoint went offline.
--- @field alerts integer Offline alerts fired during the current outage.
--- @field lastAlert integer|nil os.time() of the last offline alert.
--- @field type string|nil Product type.
--- @field ip string|nil IP address.
--- @field name string|nil Name from the endpoint's own status.
--- @field version string|nil Endpoint firmware.
--- @field mac string|nil MAC address.
--- @field signal boolean|nil Encoder: input signal present.
--- @field hdmi boolean|nil Decoder: display connected.
--- @field source integer|nil Decoder: encoder id the video comes from (0 = none).
--- @field audioSource integer|nil Decoder: encoder id the audio comes from.
--- @field mode string|nil Decoder: "MX" or "VW".
--- @field resolution integer|nil Decoder: output resolution code.
--- @field videoOutput boolean|nil Decoder: HDMI output enabled.
--- @field muted boolean|nil Decoder: output muted.
--- @field guestEnabled boolean|nil Whether the RS-232 port is set GUEST ON, as for a bound serial driver.
--- @field fresh boolean|nil Restored from storage and not yet polled.

--- @class SystemChange
--- @field type string "added", "online", "offline", "signal", "display", "source", "audio", "name", or "mode".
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
  "mac",
}

--- @class System
--- @field _endpoints table<string, Endpoint> Endpoints by key ("ENC:2").
--- @field _saved table<string, table> The persisted fields as last written or restored.
--- @field firmware string|nil Controller firmware.
--- @field hostname string|nil Controller host name.
--- @field polled boolean Whether a status block has been applied since load.
local System = {}
System.__index = System

--- Builds the key an endpoint is stored under.
--- @param kind EndpointKind The endpoint kind.
--- @param id integer The endpoint id.
--- @return string key The key.
function System.key(kind, id)
  return kind .. ":" .. tostring(id)
end

--- Creates the system model and restores persisted endpoints.
--- @return System system A new system model.
function System:new()
  local instance = setmetatable({}, self)
  instance._endpoints = {}
  instance.polled = false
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
--- @return integer total All known endpoints.
function System:offlineCount()
  local offline, total = 0, 0
  for _, endpoint in pairs(self._endpoints) do
    total = total + 1
    if not endpoint.online then
      offline = offline + 1
    end
  end
  return offline, total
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
  self.polled = false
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
--- @param changeType string|nil Change type to report when the value changes.
--- @param quiet boolean True when the reading is not a transition (first sighting, or restored).
local function track(changes, endpoint, field, value, changeType, quiet)
  if value == nil or endpoint[field] == value then
    return
  end
  endpoint[field] = value
  if changeType and not quiet then
    changes[#changes + 1] = { type = changeType, kind = endpoint.kind, id = endpoint.id, value = value }
  end
end

--- @private
--- @param endpoint Endpoint The endpoint.
--- @param reachable boolean Whether this poll read the endpoint as reachable.
--- @param now integer Current os.time().
--- @param changes SystemChange[] Change list to append to.
function System:_reach(endpoint, reachable, now, changes)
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
  endpoint.misses = endpoint.misses + 1
  if endpoint.online then
    -- The outage started at the first missed poll, not the confirming one.
    endpoint.missedSince = endpoint.missedSince or now
    if endpoint.misses >= OFFLINE_POLLS then
      endpoint.online = false
      endpoint.offlineSince = endpoint.missedSince
      endpoint.missedSince = nil
      changes[#changes + 1] = { type = "offline", kind = endpoint.kind, id = endpoint.id, value = false }
    end
  elseif not endpoint.offlineSince then
    endpoint.offlineSince = now
  end
end

--- Applies a TOV GET STATUS block.
--- @param status SystemStatus The parsed status.
--- @param now integer Current os.time().
--- @return SystemChange[] changes What changed, in a stable order.
function System:applyStatus(status, now)
  local changes = {}
  self.firmware = status.firmware or self.firmware
  self.hostname = status.hostname or self.hostname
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
        self:_reach(endpoint, row.online ~= false, now, changes)
      end
      -- A restored endpoint's signal and display were not saved, so their first
      -- reading after a reload is not a transition.
      local quiet = seeding or endpoint.fresh == true
      endpoint.fresh = nil
      if group.kind == Protocol.Kind.ENCODER then
        track(changes, endpoint, "signal", row.signal, "signal", quiet)
      else
        track(changes, endpoint, "hdmi", row.hdmi, "display", quiet)
        -- Routes are always reported, even on first sighting: the proxy needs them.
        track(changes, endpoint, "source", row.source, "source", false)
        track(changes, endpoint, "mode", row.mode, "mode", quiet)
        track(changes, endpoint, "resolution", row.resolution, nil, quiet)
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
  table.sort(missing, function(a, b)
    return System.key(a.kind, a.id) < System.key(b.kind, b.id)
  end)
  for _, endpoint in ipairs(missing) do
    endpoint.present = false
    self:_reach(endpoint, false, now, changes)
  end
  self.polled = true
  return changes
end

--- Applies a TOV GET ENC|DEC n STATUS block.
--- @param kind EndpointKind The endpoint kind the block describes.
--- @param details table<integer, EndpointDetail> The parsed block.
--- @return SystemChange[] changes What changed.
function System:applyDetail(kind, details)
  local changes = {}
  for id, detail in pairs(details) do
    local endpoint = self:get(kind, id)
    if endpoint then
      track(changes, endpoint, "name", detail.name, "name", false)
      endpoint.version = detail.version or endpoint.version
      endpoint.mac = detail.mac or endpoint.mac
      if detail.guestEnabled ~= nil then
        endpoint.guestEnabled = detail.guestEnabled
      end
      if kind == Protocol.Kind.DECODER then
        if detail.selected then
          track(changes, endpoint, "audioSource", detail.selected.audio, "audio", false)
        end
        endpoint.videoOutput = detail.videoOutput
        endpoint.muted = detail.muted
      end
    else
      log:debug("Detail for unknown endpoint %s %s", kind, id)
    end
  end
  return changes
end

--- Records a route the driver just made, so the next poll does not report it as
--- a change.
--- @param decoder integer The decoder id.
--- @param signal Signal The routed signal.
--- @param encoder integer The encoder id (0 = none).
function System:noteRoute(decoder, signal, encoder)
  local endpoint = self:get(Protocol.Kind.DECODER, decoder)
  if not endpoint then
    return
  end
  if signal == Protocol.Signal.VIDEO or signal == Protocol.Signal.ALL then
    endpoint.source = encoder
  end
  if signal == Protocol.Signal.AUDIO or signal == Protocol.Signal.ALL then
    endpoint.audioSource = encoder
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
--- @return Endpoint[] due Endpoints to alert, ordered by key.
function System:dueAlerts(now, thresholdS, repeatS, held)
  local due = {}
  for _, endpoint in pairs(self._endpoints) do
    if not endpoint.online and endpoint.offlineSince and not (held and held(endpoint)) then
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
  table.sort(due, function(a, b)
    return System.key(a.kind, a.id) < System.key(b.kind, b.id)
  end)
  for _, endpoint in ipairs(due) do
    endpoint.alerts = endpoint.alerts + 1
    endpoint.lastAlert = now
  end
  return due
end

return System
