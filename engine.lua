local r = reaper
local engine = {}
local namespace = "Accessible MIDI Step Entry"
local epsilon = 1e-8
local virtualKeyboardDevice = 62

local modes = {
  { label = "Off", announcement = "Auto-advance off" },
  { label = "Bar", movement = "bar" },
  { label = "MIDI tick", movement = "tick" },
  { label = "8 subdivisions per bar", movement = "subdivision", divisions = 8 },
  { label = "16 subdivisions per bar", movement = "subdivision", divisions = 16 },
  { label = "8T subdivisions per bar", movement = "subdivision", divisions = 12 },
  { label = "16T subdivisions per bar", movement = "subdivision", divisions = 24 },
  { label = "32 subdivisions per bar", movement = "subdivision", divisions = 32 },
  { label = "64 subdivisions per bar", movement = "subdivision", divisions = 64 },
  { label = "32T subdivisions per bar", movement = "subdivision", divisions = 48 },
  { label = "64T subdivisions per bar", movement = "subdivision", divisions = 96 },
}
local subdivisionOrder = {1, 2, 3, 4, 6, 5, 7, 8, 10, 9, 11}
local validDivisions = {
  [8] = true, [12] = true, [16] = true, [24] = true, [32] = true, [48] = true, [64] = true, [96] = true,
}
local shapes = {}
for index, name in ipairs({"Whole", "Half", "Quarter", "Eighth", "Sixteenth", "Thirty-second"}) do
  local quarters = 4 / 2 ^ (index - 1)
  shapes[#shapes + 1] = {label = name .. " note", quarters = quarters}
  shapes[#shapes + 1] = {label = "Dotted " .. name:lower() .. " note", quarters = quarters * 1.5}
end

local speechCategories = {
  {key = "position", label = "Cursor position and subdivision"},
  {key = "track", label = "Track changes"},
  {key = "session", label = "Step recording status"},
  {key = "mode", label = "Movement and note duration modes"},
  {key = "focus", label = "Note, layer and item focus"},
  {key = "notes", label = "Note and item edits"},
  {key = "velocity", label = "Velocity and crescendo"},
  {key = "warning", label = "Warnings and errors"},
}

local function speechEnabled(category)
  local muted = r.GetExtState(namespace, "muted speech")
  return not ("|" .. muted .. "|"):find("|" .. category .. "|", 1, true)
end

local function speak(message, category)
  if message and message ~= "" and speechEnabled(category or "warning") then
    r.osara_outputMessage(message)
  end
end

local function setting(key, default)
  return tonumber(r.GetExtState(namespace, key)) or default
end

local function position(context, time)
  time = time or r.GetCursorPositionEx(context.project)
  local qn = r.TimeMap2_timeToQN(context.project, time)
  local bar, first, last = r.TimeMap_QNToMeasures(context.project, qn + epsilon)
  return {time = time, qn = qn, bar = bar, first = first, last = last}
end

local function selectedTrack(project)
  if r.CountSelectedTracks(project) == 1 then return r.GetSelectedTrack(project, 0) end
  if r.CountSelectedTracks(project) > 1 then return end
  if r.CountSelectedMediaItems(project) == 1 then
    return r.GetMediaItemTrack(r.GetSelectedMediaItem(project, 0))
  end
  local editor = r.MIDIEditor_GetActive()
  local take = editor and r.MIDIEditor_GetTake(editor)
  if take and r.ValidatePtr2(project, take, "MediaItem_Take*") then
    return r.GetMediaItemTrack(r.GetMediaItemTake_Item(take))
  end
end

local function scanTrack(context, track, time, endQN)
  local cursor = position(context, time)
  local scan = { limit = r.TimeMap2_QNToTime(context.project, math.max(cursor.last, endQN or cursor.last)) }
  for index = 0, r.CountTrackMediaItems(track) - 1 do
    local item = r.GetTrackMediaItem(track, index)
    local itemStart = r.GetMediaItemInfo_Value(item, "D_POSITION")
    local itemEnd = itemStart + r.GetMediaItemInfo_Value(item, "D_LENGTH")
    local take = r.GetActiveTake(item)
    if time >= itemStart - epsilon and time < itemEnd - epsilon then
      scan.covered = true
      if take and r.TakeIsMIDI(take) then
        if scan.take then scan.overlap = true end
        scan.take = take
        if r.IsMediaItemSelected(item) then
          scan.selectedCount = (scan.selectedCount or 0) + 1
          scan.selected = take
        end
      end
    elseif itemStart > time then
      scan.limit = math.min(scan.limit, itemStart)
    elseif itemEnd <= time + epsilon and (not scan.previousEnd or itemEnd > scan.previousEnd) then
      scan.previousEnd = itemEnd
      scan.extend = context.created[item] and item or nil
    elseif itemEnd == scan.previousEnd and not context.created[item] then
      scan.extend = nil
    end
  end
  if scan.overlap then scan.take = scan.selectedCount == 1 and scan.selected or nil end
  return scan
end

local function extendItem(context, item, limit)
  local project = context.project
  local first = r.GetMediaItemInfo_Value(item, "D_POSITION")
  if not r.MIDI_SetItemExtents(item, r.TimeMap2_timeToQN(project, first),
      r.TimeMap2_timeToQN(project, limit)) then return false end
  r.UpdateItemInProject(item)
  if not context.recordUndoOpen then
    r.Undo_OnStateChange_Item(project, "Extend MIDI item for step recording", item)
  end
  return true
end

local function resolveTake(context, track, time, create, endQN)
  if not track or not r.ValidatePtr2(context.project, track, "MediaTrack*") then
    return nil, "Select one track first. "
  end
  local scan = scanTrack(context, track, time, endQN)
  local project = context.project
  if scan.take then
    local item = r.GetMediaItemTake_Item(scan.take)
    if endQN and context.created[item] then
      local first = r.GetMediaItemInfo_Value(item, "D_POSITION")
      local last = first + r.GetMediaItemInfo_Value(item, "D_LENGTH")
      if r.TimeMap2_QNToTime(project, endQN) > last + epsilon and scan.limit > last + epsilon then
        if extendItem(context, item, scan.limit) then return r.GetActiveTake(item) end
      end
    end
    return scan.take
  end
  if scan.overlap then return nil, "Select one of the overlapping MIDI items. " end
  if scan.covered then return nil, "This position is occupied by an audio or empty item. " end
  if not create then return nil, "No MIDI item here. " end
  if scan.limit <= time + epsilon then return nil, "There is no room for a MIDI item here. " end

  if scan.extend and extendItem(context, scan.extend, scan.limit) then
    return r.GetActiveTake(scan.extend)
  end
  if not context.recordUndoOpen then r.Undo_BeginBlock2(project) end
  local item = r.CreateNewMIDIItemInProj(track, time, scan.limit, false)
  if item then
    context.created[item] = track
    r.SetMediaItemInfo_Value(item, "B_LOOPSRC", 0)
    r.SelectAllMediaItems(project, false)
    r.SetMediaItemSelected(item, true)
    r.UpdateArrange()
  end
  if not context.recordUndoOpen then
    r.Undo_EndBlock2(project, "Create MIDI item for step recording", item and 4 or 0)
  end
  if not item then return nil, "Could not create a MIDI item here. " end
  return r.GetActiveTake(item), "Created a MIDI item. "
end

local function ticksPerQuarter()
  return r.SNM_GetIntConfigVar and math.max(1, r.SNM_GetIntConfigVar("miditicksperbeat", 960)) or 960
end

local function report(context, prefix, category)
  if prefix and not speechEnabled(category or "warning") then prefix = nil end
  if not speechEnabled("position") then
    if prefix then r.osara_outputMessage(prefix) end
    return
  end
  local pos = position(context)
  local step = (pos.last - pos.first) / context.divisions
  local index = math.max(0, math.floor((pos.qn - pos.first + epsilon) / step))
  local slotQN = pos.first + index * step
  local track = selectedTrack(context.project)
  local take = track and scanTrack(context, track, pos.time).take
  local ppq = (pos.qn - slotQN) * ticksPerQuarter()
  if take then
    ppq = r.MIDI_GetPPQPosFromProjQN(take, pos.qn) - r.MIDI_GetPPQPosFromProjQN(take, slotQN)
  end
  local offset = math.max(0, math.floor(0.5 + ppq))
  local ruler = r.format_timestr_pos(pos.time, "", 2):gsub("%.", " dot ")
  if context.shapeMode then
    speak(string.format("%s%s. %s.", prefix or "", ruler, shapes[context.shape].label), "position")
    return
  end
  local ticks = offset == 0 and "" or string.format(", plus %d MIDI ticks", offset)
  speak(string.format("%s%s. Subdivision %d of %d%s.", prefix or "", ruler,
    index + 1, context.divisions, ticks), "position")
end

local function itemBounds(context)
  local first = r.GetMediaItemInfo_Value(context.item, "D_POSITION")
  return first, first + r.GetMediaItemInfo_Value(context.item, "D_LENGTH")
end

local function move(context, kind, direction)
  local pos = position(context)
  local project = context.project
  local target
  if kind == "bar" then
    if direction > 0 then
      target = pos.last
    else
      local _, previous = r.TimeMap_QNToMeasures(project, pos.first - epsilon)
      target = previous
    end
  elseif kind == "shape" then
    target = pos.qn + direction * shapes[context.shape].quarters
  elseif kind == "tick" then
    local track = selectedTrack(project)
    local take = track and scanTrack(context, track, pos.time).take
    target = pos.qn + direction / ticksPerQuarter()
    if take then
      local ppq = r.MIDI_GetPPQPosFromProjTime(take, pos.time)
      target = r.MIDI_GetProjQNFromPPQPos(take, ppq + direction)
    end
  else
    local step = (pos.last - pos.first) / context.divisions
    local index = (pos.qn - pos.first) / step
    if direction > 0 then
      target = math.min(pos.last, pos.first + (math.floor(index + epsilon) + 1) * step)
    elseif index > epsilon then
      target = pos.first + (math.ceil(index - epsilon) - 1) * step
    else
      local _, previous = r.TimeMap_QNToMeasures(project, pos.first - epsilon)
      target = pos.first - (pos.first - previous) / context.divisions
    end
  end
  local destination = math.max(0, r.TimeMap2_QNToTime(project, target))
  r.SetEditCurPos2(project, destination, true, false)
end

local function metronomeVoice(context, time, settings)
  local pos = position(context, time)
  local queryTime = r.TimeMap2_QNToTime(context.project, pos.qn + epsilon)
  local denominator, pattern = r.TimeMap_GetMetronomePattern(context.project, queryTime, "EXTENDED")
  local numerator, signatureDenominator = r.TimeMap_GetTimeSigAtTime(context.project, queryTime)
  local beats = {}
  for symbol in (pattern or ""):upper():gmatch("[A-DT1-4%.%-]") do
    beats[#beats + 1] = tonumber(symbol) or (symbol == "T" and 2
      or (symbol:match("[A-D]") and symbol:byte() - 64 or 0))
  end
  if #beats == 0 then return end
  if settings.patternLow and pattern:match("^[12]+$") and #beats <= 32 then
    -- Old REAPER versions report every non-primary beat as 2. Recover
    -- rests when the project pattern agrees with the active accent map.
    local raw, matches = {}, true
    for index = 1, #beats do
      local word = index <= 16 and settings.patternLow or settings.patternHigh
      local code = math.floor(word / 4 ^ ((index - 1) % 16)) % 4
      if (code == 1 and 1 or 2) ~= beats[index] then matches = false; break end
      raw[index] = code == 3 and 2 or code
    end
    if matches then beats = raw end
  end
  local signatureLength = numerator and numerator > 0
    and numerator * 4 / math.max(1, signatureDenominator or denominator or 4)
    or pos.last - pos.first
  local fraction = math.max(0, (pos.qn - pos.first) / signatureLength)
  local patternPosition = fraction * #beats
  local beatIndex = math.floor(patternPosition + epsilon)
  local beat = math.min(#beats, beatIndex + 1)
  if beats[beat] == 0 then return 0 end
  if settings.speed > 1 and #beats <= (numerator or #beats)
      and math.floor((patternPosition - beatIndex) * settings.speed + epsilon) > 0 then
    return 2
  end
  if beat == 1 and fraction > epsilon then
    return beats[2] or 2
  end
  return beats[beat]
end

local function editRange(context, time)
  local item, take = context.item, context.take
  local first, last = itemBounds(context)
  if time < first - epsilon or time >= last - epsilon then
    return nil, "Cursor is outside the MIDI item. "
  end
  local start = math.floor(0.5 + r.MIDI_GetPPQPosFromProjTime(take, time))
  local limit = r.MIDI_GetPPQPosFromProjTime(take, last)
  local sourceLength, lengthIsQN = r.GetMediaSourceLength(r.GetMediaItemTake_Source(take))
  if lengthIsQN and r.GetMediaItemInfo_Value(item, "B_LOOPSRC") ~= 0 then
    local qn = r.TimeMap2_timeToQN(context.project, time)
    local ppqPerSourceQN = (r.MIDI_GetPPQPosFromProjQN(take, qn + 1)
      - r.MIDI_GetPPQPosFromProjQN(take, qn)) / r.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE")
    limit = math.min(limit, sourceLength * ppqPerSourceQN)
  end
  limit = math.floor(limit + epsilon)
  if start < 0 or start >= limit then
    return nil, "This position is outside the first MIDI source pass. "
  end
  return start, limit
end

local function metronomeSettings(context)
  local revision = r.VMKStep_SettingsRevision and r.VMKStep_SettingsRevision()
    or r.VMKStep_SampleRevision and r.VMKStep_SampleRevision() or 0
  local activeSpeed
  for index, command in ipairs({42456, 42457, 42458}) do
    if r.GetToggleCommandStateEx(0, command) == 1 then
      activeSpeed = 2 ^ (index - 1)
      break
    end
  end
  local fingerprint = {revision, activeSpeed or 0}
  if r.SNM_GetIntConfigVar and r.SNM_GetDoubleConfigVar then
    for _, name in ipairs({"projmetrof1", "projmetrof2", "projmetrobeatlen", "projmetroclick"}) do
      fingerprint[#fingerprint + 1] = r.SNM_GetIntConfigVar(name, -1)
    end
    fingerprint[#fingerprint + 1] = r.SNM_GetDoubleConfigVar("projmetrov1", -1)
    fingerprint[#fingerprint + 1] = r.SNM_GetDoubleConfigVar("projmetrov2", -1)
  end
  local cacheKey = table.concat(fingerprint, "/")
  if context.settingsRevision == cacheKey then return context.metronomeSettings end
  local settings = { speed = 1, samples = {} }
  context.settingsRevision, context.metronomeSettings = cacheKey, settings
  local temp = os.getenv("TEMP") or os.getenv("TMP")
  if not temp then return settings end
  local path = temp .. "/vmk-metronome-config-" .. r.genGuid():gsub("[^%w]", "") .. ".rpp"
  local _, projectFile = r.EnumProjects(-1)
  local projectDirectory = projectFile:match("^(.*[/\\])") or (r.GetProjectPathEx(context.project, "") .. "/")
  r.Main_SaveProjectEx(context.project, path, 0)
  local file = io.open(path, "r")
  if not file then return settings end
  local inMetronome
  for line in file:lines() do
    if line:match("^%s*<METRONOME ") then
      inMetronome = true
    elseif inMetronome then
      local volume = line:match("^%s*(VOL%s+.+)$")
      local frequency = line:match("^%s*(FREQ%s+.+)$")
      local length = line:match("^%s*(BEATLEN%s+%d+)")
      settings.volume = volume or settings.volume
      settings.frequency = frequency or settings.frequency
      settings.length = length or settings.length
      local samples = line:match("^%s*SAMPLES%s+(.+)$")
      if samples then
        for sample in samples:gmatch('"([^"]*)"') do
          if sample ~= "" and not sample:match("^%a:[/\\]") and not sample:match("^[/\\]") then
            local candidate = projectDirectory .. sample
            local probe = io.open(candidate, "rb")
            if probe then probe:close(); sample = candidate else sample = temp .. "/" .. sample end
          end
          settings.samples[#settings.samples + 1] = sample
        end
      end
      local speed = tonumber(line:match("^%s*MULT%s+(%S+)"))
      if speed and speed > 0 then settings.speed = speed end
      local high, low = line:match("^%s*PATTERN%s+(%d+)%s+(%d+)")
      if high then settings.patternHigh, settings.patternLow = tonumber(high), tonumber(low) end
      if line:match("^%s*>") then break end
    elseif line:match("^%s*<TRACK ") then
      break
    end
  end
  file:close()
  os.remove(path)
  settings.speed = activeSpeed or settings.speed
  if settings.volume and settings.frequency and settings.length then
    local primary = (settings.samples[1] or ""):gsub('["\r\n]', "")
    local secondary = (settings.samples[2] or ""):gsub('["\r\n]', "")
    settings.sourceState = table.concat({settings.volume, settings.frequency, settings.length,
      string.format('SAMPLES "%s" "%s"', primary, secondary)}, "\n")
  end
  return settings
end

local function playNotes(project, track, notes)
  if #notes > 0 and r.VMKStep_PlayNotes then
    r.VMKStep_PlayNotes(project, track, table.concat(notes))
  end
end

local function notesAtCursor(context, track, time)
  if not track then return {} end
  local take = scanTrack(context, track, time).take
  if not take then return {} end
  local item = r.GetMediaItemTake_Item(take)
  local pos = position(context, time)
  local tick = r.MIDI_GetPPQPosFromProjTime(take, time)
  local first, last = itemBounds({item = item})
  local clipStart = r.MIDI_GetPPQPosFromProjTime(take, first)
  local clipEnd = r.MIDI_GetPPQPosFromProjTime(take, last)
  local halfStep = math.min(0.125, (context.shapeMode and shapes[context.shape].quarters
    or (pos.last - pos.first) / context.divisions) / 2)
  local low = r.MIDI_GetPPQPosFromProjQN(take, pos.qn - halfStep)
  local high = r.MIDI_GetPPQPosFromProjQN(take, pos.qn + halfStep)
  local period
  if r.GetMediaItemInfo_Value(item, "B_LOOPSRC") ~= 0 then
    local length, lengthIsQN = r.GetMediaSourceLength(r.GetMediaItemTake_Source(take))
    if lengthIsQN and length > 0 then
      local ppqPerQN = r.MIDI_GetPPQPosFromProjQN(take, pos.qn + 1) - tick
      period = math.floor(length * ppqPerQN / r.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE") + 0.5)
    end
  end
  local notes = {}
  local _, count = r.MIDI_CountEvts(take)
  for index = 0, count - 1 do
    local ok, _, muted, onset, ending, channel, pitch, velocity = r.MIDI_GetNote(take, index)
    if ok then
      local sourceOnset = onset
      if period and period > 0 then
        onset = onset + math.max(0, math.floor((tick - onset) / period + 0.5)) * period
      end
      local matches
      if context.exactTick then
        matches = math.floor(onset + 0.5) == math.floor(tick + 0.5)
      else
        matches = onset >= low - epsilon and onset < high - epsilon
      end
      if matches and onset >= math.floor(clipStart + 0.5) and onset < clipEnd - epsilon then
        notes[#notes + 1] = {index = index, onset = sourceOnset, ending = ending,
          channel = channel, pitch = pitch, velocity = velocity, muted = muted}
      end
    end
  end
  return notes, take, item
end

local function itemNotes(take, layer)
  local notes = {}
  local _, count = r.MIDI_CountEvts(take)
  for index = 0, count - 1 do
    local ok, _, muted, onset, ending, channel, pitch, velocity = r.MIDI_GetNote(take, index)
    if ok and (not layer or (layer.channel == channel and layer.pitch == pitch)) then
      notes[#notes + 1] = {index = index, onset = onset, ending = ending,
        channel = channel, pitch = pitch, velocity = velocity, muted = muted}
    end
  end
  return notes
end

local function sameNote(a, b)
  return a.index == b.index and a.onset == b.onset and a.ending == b.ending
    and a.channel == b.channel and a.pitch == b.pitch
end

local function focusedIndex(context, notes, take, time)
  local focus = context.noteFocus
  if not focus or focus.take ~= take or math.abs(focus.time - time) >= epsilon then return end
  for index, note in ipairs(notes) do
    if sameNote(note, focus.note) then return index end
  end
end

local function previewGroup(context, track, item, notes)
  if not item or r.GetMediaItemInfo_Value(item, "B_MUTE") ~= 0 then return end
  local encoded = {}
  for _, note in ipairs(notes) do
    if not note.muted and note.velocity > 0 then
      encoded[#encoded + 1] = string.format("%02x%02x%02x", note.channel, note.pitch, note.velocity)
    end
  end
  playNotes(context.project, track, encoded)
end

local function pitchName(pitch)
  local names = {"C", "C sharp", "D", "D sharp", "E", "F", "F sharp", "G", "G sharp", "A", "A sharp", "B"}
  return names[pitch % 12 + 1] .. " " .. tostring(math.floor(pitch / 12) - 1)
end

local function toggleItemScope(context, track, time)
  if context.itemScope then
    context.itemScope, context.noteFocus = nil, nil
    speak("Step scope.", "focus")
    return
  end
  local take = track and scanTrack(context, track, time).take
  if not take then speak("No MIDI item here."); return end
  context.noteFocus = nil
  context.itemScope = {take = take, item = r.GetMediaItemTake_Item(take), track = track}
  speak("Entire MIDI item selected.", "focus")
end

local function previewItemBar(context, scope)
  if not r.VMKStep_PlayPhrase or r.GetMediaItemInfo_Value(scope.item, "B_MUTE") ~= 0 then return end
  local project = context.project
  local first, last = itemBounds(scope)
  local cursor = math.max(first, math.min(last - epsilon, r.GetCursorPositionEx(project)))
  local pos = position(context, cursor)
  first = math.max(first, r.TimeMap2_QNToTime(project, pos.first))
  last = math.min(last, r.TimeMap2_QNToTime(project, pos.last))
  local encoded = {}
  for _, note in ipairs(itemNotes(scope.take, scope.layer)) do
    local onset = r.MIDI_GetProjTimeFromPPQPos(scope.take, note.onset)
    if not note.muted and note.velocity > 0 and onset >= first - epsilon and onset < last - epsilon then
      local ending = math.min(last, r.MIDI_GetProjTimeFromPPQPos(scope.take, note.ending))
      local on = math.max(0, math.floor((onset - first) * 1000 + 0.5))
      local off = math.min(120000, math.max(on + 1, math.floor((ending - first) * 1000 + 0.5)))
      if off > on then
        encoded[#encoded + 1] = string.format("%02x%02x%02x%08x%08x", note.channel, note.pitch, note.velocity, on, off)
      end
      if #encoded == 512 then break end
    end
  end
  if #encoded > 0 then r.VMKStep_PlayPhrase(project, scope.track, table.concat(encoded)) end
end

local function cycleItemLayer(context, direction)
  local scope = context.itemScope
  local layers, seen = {}, {}
  for _, note in ipairs(itemNotes(scope.take)) do
    local key = note.pitch * 16 + note.channel
    if not seen[key] then
      seen[key] = true
      layers[#layers + 1] = note
    end
  end
  if #layers == 0 then scope.layer = nil; speak("This item has no notes.", "focus"); return end
  table.sort(layers, function(a, b)
    return a.pitch * 16 + a.channel < b.pitch * 16 + b.channel
  end)
  local current = 0
  for index, layer in ipairs(layers) do
    if scope.layer and layer.pitch == scope.layer.pitch and layer.channel == scope.layer.channel then
      current = index
      break
    end
  end
  local index = (current + direction) % (#layers + 1)
  scope.layer = layers[index]
  if not scope.layer then
    speak("All layers in the MIDI item. Previewing one bar.", "focus")
    previewItemBar(context, scope)
    return
  end
  local layer = scope.layer
  local name = r.GetTrackMIDINoteNameEx(context.project, scope.track, layer.pitch, layer.channel)
  speak(string.format("Item layer %d of %d, %s, MIDI %d, channel %d.", index, #layers,
    name and name ~= "" and name or pitchName(layer.pitch), layer.pitch, layer.channel + 1), "focus")
  previewGroup(context, scope.track, scope.item, {layer})
end

local function cycleNote(context, direction)
  local track, time = selectedTrack(context.project), r.GetCursorPositionEx(context.project)
  local notes, take, item = notesAtCursor(context, track, time)
  if #notes == 0 then context.noteFocus = nil; speak("No notes at this step.", "focus"); return end
  table.sort(notes, function(a, b)
    if a.pitch ~= b.pitch then return a.pitch < b.pitch end
    return a.index < b.index
  end)
  local index = ((focusedIndex(context, notes, take, time) or 0) + direction) % (#notes + 1)
  local note = notes[index]
  if note then
    context.noteFocus = {take = take, time = time, note = note}
    local named = r.GetTrackMIDINoteNameEx(context.project, track, note.pitch, note.channel)
    local label = named and named ~= "" and named or pitchName(note.pitch)
    speak(string.format("Note %d of %d, %s, MIDI %d, velocity %d%s.", index, #notes, label,
      note.pitch, note.velocity, note.muted and ", muted" or ""), "focus")
    previewGroup(context, track, item, {note})
  else
    context.noteFocus = nil
    speak("All notes at this step.", "focus")
    previewGroup(context, track, item, notes)
  end
end

local function audition(context, track, time)
  if r.GetToggleCommandStateEx(0, 40364) == 1 and (r.VMKStep_PlayProjectClick or r.VMKStep_PlayClick) then
    local settings = metronomeSettings(context)
    local pos = position(context, time)
    if context.primaryClickBar ~= pos.bar then context.primaryClickBar = nil end
    local voice = metronomeVoice(context, time, settings)
    local downbeat = voice == 1 and math.abs(pos.qn - pos.first) <= epsilon
    local repeatedDownbeat = downbeat and context.primaryClickBar == pos.bar
    if voice and voice ~= 0 and not repeatedDownbeat then
      if downbeat then context.primaryClickBar = pos.bar end
      if r.VMKStep_PlayProjectClick and settings.sourceState then
        r.VMKStep_PlayProjectClick(context.project, voice, settings.sourceState,
          settings.samples[voice] or "", settings.speed)
      else
        r.VMKStep_PlayClick(context.project, voice, settings.samples[voice] or "")
      end
    end
  end
  local notes, _, item = notesAtCursor(context, track, time)
  previewGroup(context, track, item, notes)
end

local function changed(context, target, description)
  r.MIDI_Sort(target.take)
  r.UpdateItemInProject(target.item)
  if not context.recordUndoOpen then
    r.Undo_OnStateChange_Item(target.project, description, target.item)
  end
  if r.MIDI_RefreshEditors then r.MIDI_RefreshEditors(target.take) end
end

local function closeRecordUndo(context)
  if not context.recordUndoOpen then return end
  context.recordUndoOpen = nil
  local index = 0
  local project = r.EnumProjects(index)
  while project do
    if project == context.project then
      r.Undo_EndBlock2(project, "Recorded media", 4)
      return
    end
    index = index + 1
    project = r.EnumProjects(index)
  end
end

local function noteKey(channel, pitch)
  return channel * 128 + pitch
end

local function clampVelocity(value)
  return math.max(1, math.min(127, value))
end

local function itemVelocityGain(item, take)
  return math.max(0, r.GetMediaItemInfo_Value(item, "D_VOL"))
    * math.max(0, r.GetMediaItemTakeInfo_Value(take, "D_VOL"))
end

local function effectiveVelocity(stored, gain)
  return math.min(127, math.floor(stored * gain))
end

local function storedVelocity(effective, gain)
  local upper = clampVelocity(math.ceil(effective / gain))
  local lower = math.max(1, upper - 1)
  if math.abs(effectiveVelocity(lower, gain) - effective)
      < math.abs(effectiveVelocity(upper, gain) - effective) then return lower end
  return upper
end

local function samplerVelocityWarning(track, lowest, highest, notes)
  if not track or not r.TrackFX_GetCount then return end
  for fx = 0, r.TrackFX_GetCount(track) - 1 do
    local _, name = r.TrackFX_GetFXName(track, fx, "")
    local _, identifier = r.TrackFX_GetNamedConfigParm(track, fx, "fx_ident")
    if (name:lower():find("reasamplomatic", 1, true)
        or (identifier or ""):lower():find("reasamplomatic", 1, true))
        and r.TrackFX_GetEnabled(track, fx) and not r.TrackFX_GetOffline(track, fx) then
      local params = {}
      for index = 0, r.TrackFX_GetNumParams(track, fx) - 1 do
        local ok, label = r.TrackFX_GetParamName(track, fx, index, "")
        if ok then params[label:lower()] = index end
      end
      local function value(label, fallback)
        local param = params[label]
        if param ~= nil then return r.TrackFX_GetParam(track, fx, param) end
        return fallback
      end
      local first = math.floor(value("note range start", 0) * 127 + 0.5)
      local last = math.floor(value("note range end", 1) * 127 + 0.5)
      local channel = math.floor(value("midi channel", 0) * 16 + 0.5)
      local applies = not notes or #notes == 0
      for _, note in ipairs(notes or {}) do
        if not note.muted and note.pitch >= first and note.pitch <= last
            and (channel == 0 or channel == note.channel + 1) then
          applies = true
          break
        end
      end
      if applies then
        local minimum = math.floor(value("minimum velocity", 1 / 127) * 127 + 0.5)
        local maximum = math.floor(value("maximum velocity", 1) * 127 + 0.5)
        local minGain = value("gain for minimum velocity")
        -- Older RS5k versions fix the maximum-velocity gain at unity.
        local maxGain = value("gain for maximum velocity", 1)
        local advice = {}
        if lowest < minimum then
          advice[#advice + 1] = "Notes below Minimum velocity " .. minimum .. " will not trigger."
        end
        if highest > maximum then
          advice[#advice + 1] = "Notes above Maximum velocity " .. maximum .. " will not trigger."
        end
        if minGain and math.abs(minGain - maxGain) < 0.00001 then
          advice[#advice + 1] = minGain <= 0.00001
            and "Both velocity gains are at silence."
            or "Velocity does not change sample loudness because both velocity gains are equal. Lower Gain for minimum velocity for a louder response to harder hits."
        end
        if #advice > 0 then return "ReaSamplOmatic5000, FX " .. (fx + 1) .. ". " .. table.concat(advice, " ") end
      end
    end
  end
end

local function withSamplerWarning(message, warning)
  if not warning or not speechEnabled("warning") then return message end
  if not speechEnabled("velocity") then
    speak(warning)
    return message
  end
  return message .. " " .. warning
end

local function fixedVelocity(context, track)
  if not track then return end
  local value = context.fixedVelocities[r.GetTrackGUID(track)]
  return value and value > 0 and value or nil
end

local function saveFixedVelocity(context, track, value)
  context.fixedVelocities[r.GetTrackGUID(track)] = value
  local entries = {}
  for guid, saved in pairs(context.fixedVelocities) do
    entries[#entries + 1] = guid .. "=" .. saved
  end
  r.SetExtState(namespace, "fixed velocities", table.concat(entries, ";"), true)
end

local function editNotes(context, track, time, notes, adjustment)
  local scope = not notes and context.itemScope
  local velocityChange = adjustment and not adjustment.transpose and adjustment
  local shapeEnd = notes and context.shapeMode
    and (r.TimeMap2_timeToQN(context.project, time) + shapes[context.shape].quarters) or nil
  if notes and track and not context.recordUndoOpen and setting("step undo", 1) == 0 then
    r.Undo_BeginBlock2(context.project)
    context.recordUndoOpen = true
  end
  local take, message
  if scope then take = scope.take else
    take, message = resolveTake(context, track, time, notes ~= nil, shapeEnd)
  end
  if not take then return 0, message end
  local target = { project = context.project, take = take, item = r.GetMediaItemTake_Item(take) }
  local start, limit
  if not scope then
    start, limit = editRange(target, time)
    if not start then return 0, limit end
  end
  local snapshot = context.original[take]
  if not context.created[target.item] then
    local ok, bytes = r.MIDI_GetAllEvts(take, "")
    if not ok then return 0, "Could not preserve the original MIDI for Escape. " end
    if snapshot and snapshot.after ~= bytes then
      return 0, "This take was edited outside Step Entry. Pause or cancel before continuing. "
    end
    snapshot = snapshot or { bytes = bytes, item = target.item }
  end
  local existing, velocityPreview = {}, {}
  local affected, matched, lowest, highest = 0, 0, 127, 1
  local group = scope and itemNotes(take, scope.layer) or notesAtCursor(context, track, time)
  local focus = not scope and focusedIndex(context, group, take, time)
  if adjustment and adjustment.transpose then
    for _, note in ipairs(group) do
      if (not focus or note == group[focus])
          and (note.pitch + adjustment.transpose < 0 or note.pitch + adjustment.transpose > 127) then
        return 0, "Transposition would move a note outside MIDI pitch 0 to 127. "
      end
    end
  end
  local first, last = math.huge, -math.huge
  local durationProgress
  if velocityChange and velocityChange.curve then
    local itemStart, itemEnd = itemBounds(target)
    local firstTick = r.MIDI_GetPPQPosFromProjTime(take, itemStart)
    local endTick = r.MIDI_GetPPQPosFromProjTime(take, itemEnd)
    local visible = {}
    for _, note in ipairs(group) do
      if note.onset >= firstTick - epsilon and note.onset < endTick - epsilon then
        visible[#visible + 1] = note
        first, last = math.min(first, note.onset), math.max(last, note.onset)
      end
    end
    group = visible
    if velocityChange.duration and first < math.huge then
      durationProgress = velocityChange.duration(take, first, itemEnd)
    end
  end
  if durationProgress then
    local withinDuration = {}
    for _, note in ipairs(group) do
      if durationProgress(note.onset) <= 1 + epsilon then withinDuration[#withinDuration + 1] = note end
    end
    group = withinDuration
  end
  local transposedFocus
  local replacing = notes and context.noteFocus ~= nil
  if context.noteFocus and not focus then
    return 0, "The focused note changed. Select it again. "
  end
  if replacing and (not focus or #notes ~= 1) then
    return 0, not focus and "The focused note changed. Select it again. "
      or "Play one key to replace the focused note. "
  end
  if focus and (not notes or replacing) then group = {group[focus]} end
  if notes and not replacing then
    local _, count = r.MIDI_CountEvts(take)
    for index = 0, count - 1 do
      local ok, _, _, onset, _, channel, pitch = r.MIDI_GetNote(take, index)
      if ok and math.floor(onset + 0.5) == start then existing[noteKey(channel, pitch)] = true end
    end
  else
    for i = #group, 1, -1 do
      local note = group[i]
      if replacing then
        if r.MIDI_SetNote(take, note.index, nil, nil, nil, nil, nil, notes[1].pitch, nil, true) then
          affected = affected + 1
          context.noteFocus = nil
        end
      elseif adjustment and adjustment.transpose then
        local pitch = note.pitch + adjustment.transpose
        if r.MIDI_SetNote(take, note.index, nil, nil, nil, nil, nil, pitch, nil, true) then
          affected = affected + 1
          note.pitch = pitch
          if focus then transposedFocus = note end
          if not note.muted and #velocityPreview < 32 then
            velocityPreview[#velocityPreview + 1] = string.format("%02x%02x%02x", note.channel, pitch, note.velocity)
          end
        end
      elseif velocityChange then
        matched = matched + 1
        local velocity
        if velocityChange.curve then
          local progress = durationProgress and durationProgress(note.onset)
            or (last > first and (note.onset - first) / (last - first) or 0)
          local fraction = velocityChange.curve(math.max(0, math.min(1, progress)))
          velocity = math.floor(0.5 + velocityChange.start
            + (velocityChange.final - velocityChange.start) * fraction)
          if velocityChange.gain then velocity = storedVelocity(velocity, velocityChange.gain) end
        else
          velocity = velocityChange.value or clampVelocity(note.velocity + velocityChange.delta)
        end
        if velocity ~= note.velocity then
          if r.MIDI_SetNote(take, note.index, nil, nil, nil, nil, nil, nil, velocity, true) then
            affected = affected + 1
          else
            velocity = note.velocity
          end
        end
        lowest, highest = math.min(lowest, velocity), math.max(highest, velocity)
        if not note.muted and #velocityPreview < 32 then
          velocityPreview[#velocityPreview + 1] = string.format("%02x%02x%02x", note.channel, note.pitch, velocity)
        end
      elseif r.MIDI_DeleteNote(take, note.index) then
        affected = affected + 1
        context.noteFocus = nil
      end
    end
  end
  if notes and not replacing then
    local pos = position(context, time)
    local duration = (pos.last - pos.first) / context.divisions
    local endPPQ = not context.shapeMode and modes[context.mode].movement == "tick" and start + 1
      or math.floor(0.5 + r.MIDI_GetPPQPosFromProjQN(take, shapeEnd or pos.qn + duration))
    local stop = math.min(limit, endPPQ)
    local pending = context.pendingVelocity
    local override = pending and pending.track == track and math.abs(pending.time - time) < epsilon
      and pending.value
    for _, note in ipairs(notes) do
      if not existing[noteKey(note.channel, note.pitch)] and r.MIDI_InsertNote(
          take, false, false, start, math.max(start + 1, stop),
          note.channel, note.pitch, fixedVelocity(context, track) or override or note.velocity, true) then
        affected = affected + 1
      end
    end
    if affected > 0 and override then context.pendingVelocity = nil end
    if affected > 0 and shapeEnd and stop < endPPQ then
      message = (message or "") .. "Note length limited by the MIDI item boundary. "
    end
  end
  if affected > 0 then
    context.lastItems[track] = target.item
    context.lastItem = target.item
    changed(context, target, replacing and "Replace step note pitch" or notes and "Step record MIDI notes"
      or velocityChange and "Adjust MIDI note velocity"
      or adjustment and adjustment.transpose and "Transpose MIDI notes" or "Delete MIDI notes")
    if transposedFocus then
      context.noteFocus = nil
      for _, candidate in ipairs(notesAtCursor(context, track, time)) do
        if candidate.onset == transposedFocus.onset and candidate.ending == transposedFocus.ending
            and candidate.channel == transposedFocus.channel and candidate.pitch == transposedFocus.pitch then
          context.noteFocus = {take = take, time = time, note = candidate}
          break
        end
      end
    end
    if scope and scope.layer and adjustment and adjustment.transpose then
      scope.layer.pitch = scope.layer.pitch + adjustment.transpose
    end
    if snapshot then
      local _, after = r.MIDI_GetAllEvts(take, "")
      snapshot.after = after
      context.original[take] = snapshot
    end
  end
  return affected, nil, message, matched, lowest, highest, velocityPreview, replacing
end

local function adjustVelocity(context, command, bridge)
  local project = context.project
  local track, time = selectedTrack(project), r.GetCursorPositionEx(project)
  if not track then speak("Select one track first."); return end
  local scope = context.itemScope
  local fixed = not scope and fixedVelocity(context, track)
  local take, problem
  if scope then
    take = scope.take
  elseif not fixed then
    take, problem = resolveTake(context, track, time, false)
  end
  local current
  if fixed then
    current = fixed
  elseif scope then
    local group = itemNotes(take, scope.layer)
    if not group[1] then speak("No notes in the selected item scope."); return end
    current = group[1].velocity
  elseif take then
    local tick, errorMessage = editRange({project = project, item = r.GetMediaItemTake_Item(take),
      take = take}, time)
    if not tick then report(context, errorMessage); return end
    local group = notesAtCursor(context, track, time)
    local index = focusedIndex(context, group, take, time)
    if context.noteFocus and not index then speak("The focused note changed. Select it again."); return end
    local note = group[index or 1]
    current = note and note.velocity
  elseif problem ~= "No MIDI item here. " then
    report(context, problem)
    return
  end

  local pending = context.pendingVelocity
  local base = pending and pending.track == track and math.abs(pending.time - time) < epsilon
    and pending.value or context.lastVelocity or 96
  local change
  if command == "setVelocity" then
    local label = fixed and "Fixed track velocity (1 to 127)"
      or scope and "Selected notes velocity (1 to 127)" or "Velocity at cursor (1 to 127)"
    local ok, value = r.GetUserInputs(namespace, 1, label, tostring(current or base))
    bridge.restoreFocus()
    if not ok then return end
    local number = tonumber(value)
    if not number or number % 1 ~= 0 or number < 1 or number > 127 then
      speak("Enter a whole velocity from 1 to 127.")
      return
    end
    if r.EnumProjects(-1) ~= project or selectedTrack(project) ~= track
        or (not fixed and r.GetPlayStateEx(project) ~= 0)
        or (scope and not r.ValidatePtr2(project, scope.take, "MediaItem_Take*"))
        or math.abs(r.GetCursorPositionEx(project) - time) >= epsilon then
      speak("The step position changed. Set velocity again.")
      return
    end
    change = {value = number}
  else
    change = {delta = command == "velocityUp" and 10 or -10}
  end
  if fixed then
    local value = change.value or clampVelocity(fixed + change.delta)
    saveFixedVelocity(context, track, value)
    local warning = samplerVelocityWarning(track, value, value)
    speak(withSamplerWarning("Fixed track velocity " .. value .. ".", warning), "velocity")
    local notes, _, item = notesAtCursor(context, track, time)
    for _, note in ipairs(notes) do note.velocity = value end
    previewGroup(context, track, item, notes)
  elseif current then
    local _, errorMessage, _, matched, lowest, highest, notes = editNotes(context, track, time, nil, change)
    if errorMessage then report(context, errorMessage); return end
    if matched > 0 then
      local values = lowest == highest and tostring(lowest) or (lowest .. " to " .. highest)
      local item = r.GetMediaItemTake_Item(take)
      local gain = itemVelocityGain(item, take)
      local group = scope and itemNotes(take, scope.layer) or notesAtCursor(context, track, time)
      local warning = samplerVelocityWarning(track, effectiveVelocity(lowest, gain),
        effectiveVelocity(highest, gain), group)
      report(context, withSamplerWarning("Velocity " .. values .. ".", warning) .. " ", "velocity")
      if scope then
        previewItemBar(context, scope)
      elseif r.GetMediaItemInfo_Value(item, "B_MUTE") == 0 then
        playNotes(project, track, notes)
      end
    end
  else
    local value = change.value or clampVelocity(base + change.delta)
    context.pendingVelocity = {track = track, time = time, value = value}
    report(context, "Velocity " .. value .. " for the next notes at this position. ", "velocity")
  end
end

local function toggleFixedVelocity(context, track)
  if not track then speak("Select one track first."); return end
  local guid = r.GetTrackGUID(track)
  local saved = context.fixedVelocities[guid]
  if saved and saved > 0 then
    saveFixedVelocity(context, track, -saved)
    speak("Fixed velocity off for this track.", "velocity")
  else
    local value = saved and -saved or context.lastVelocity or 96
    saveFixedVelocity(context, track, value)
    local warning = samplerVelocityWarning(track, value, value)
    speak(withSamplerWarning("Fixed velocity on for this track. Velocity " .. value .. ".", warning), "velocity")
  end
end

local function bezierCoordinate(control, t)
  local inverse = 1 - t
  return 3 * control * inverse * inverse * t + 3 * (1 - control) * inverse * t * t + t^3
end

local function neutralBezier(progress)
  if progress == 0 or progress == 1 then return progress end
  -- These control points match a two-point REAPER envelope at zero tension.
  local low, high = 0, 1
  for _ = 1, 24 do
    local middle = (low + high) / 2
    if bezierCoordinate(0.25, middle) < progress then low = middle else high = middle end
  end
  return bezierCoordinate(0.125, (low + high) / 2)
end

-- The shape numbers follow REAPER's envelope point shapes.
local velocityCurves = {
  [0] = function(t) return t end,
  function(t) return t == 1 and 1 or 0 end,
  function(t) return t * t * (3 - 2 * t) end,
  function(t) return 1 - (1 - t)^3 end,
  function(t) return t^3 end,
  neutralBezier,
}

local function fadeDuration(project, mode, text)
  if mode == "time" then
    local whole, fraction = text:match("^(%d+)%.(%d%d?%d?)$")
    local seconds = whole and tonumber(whole .. "." .. fraction) or tonumber(text:match("^%d+$"))
    if not seconds or seconds <= 0 or seconds > 8640000 then
      return nil, "Enter a positive duration in seconds, such as 00.500."
    end
    return function(take, first, itemEnd)
      local start = r.MIDI_GetProjTimeFromPPQPos(take, first)
      local length = math.min(seconds, itemEnd - start)
      return function(onset)
        return (r.MIDI_GetProjTimeFromPPQPos(take, onset) - start) / length
      end
    end
  end
  local bars, beats, ticks = text:match("^(%d+)%.(%d+)%.(%d+)$")
  bars, beats, ticks = tonumber(bars), tonumber(beats), tonumber(ticks)
  if not bars or bars + beats + ticks == 0 or math.max(bars, beats, ticks) > 1000000 then
    return nil, "Enter a positive duration in bars, beats and ticks, such as 1.3.80."
  end
  return function(take, first, itemEnd)
    local start = r.MIDI_GetProjQNFromPPQPos(take, first)
    local time = r.MIDI_GetProjTimeFromPPQPos(take, first)
    local beat, measure = r.TimeMap2_timeToBeats(project, time)
    local ending = r.TimeMap2_beatsToTime(project, beat + beats, measure + bars)
    local target = r.TimeMap2_timeToQN(project, ending) + ticks / ticksPerQuarter()
    local length = math.min(target, r.TimeMap2_timeToQN(project, itemEnd)) - start
    return function(onset) return (r.MIDI_GetProjQNFromPPQPos(take, onset) - start) / length end
  end
end

local function crescendo(context, track, time, bridge)
  local scope = context.itemScope
  local take = scope and scope.take or (track and scanTrack(context, track, time).take)
  if not take then speak("No MIDI item here."); return end
  local layer = scope and scope.layer
  if not scope and context.noteFocus then
    local notes = notesAtCursor(context, track, time)
    local index = focusedIndex(context, notes, take, time)
    if not index then speak("The focused note changed. Select it again."); return end
    layer = notes[index]
  end
  if not r.VMKStep_CrescendoDialog then
    speak("Close and reopen REAPER to load the velocity crescendo dialog.")
    return
  end
  if not r.VMKStep_CrescendoDialogWithValues then
    speak("Close and reopen REAPER to load crescendo recall.")
    return
  end
  local item = r.GetMediaItemTake_Item(take)
  local gain = itemVelocityGain(item, take)
  if effectiveVelocity(127, gain) == 0 then
    speak("Item or take volume is too low to send an audible MIDI velocity.")
    return
  end
  local _, saved = r.GetSetMediaItemInfo_String(item, "P_EXT:VMKStepCrescendo", "", false)
  if saved ~= "" then
    saved = saved:gsub("^(%d+),(%d+),", function(start, final)
      return math.max(1, effectiveVelocity(tonumber(start), gain)) .. ","
        .. math.max(1, effectiveVelocity(tonumber(final), gain)) .. ","
    end)
  else
    local final
    local first, last = itemBounds({item = item})
    local low = r.MIDI_GetPPQPosFromProjTime(take, first)
    local high = r.MIDI_GetPPQPosFromProjTime(take, last)
    for _, note in ipairs(itemNotes(take)) do
      if note.onset >= low - epsilon and note.onset < high - epsilon then
        if final and final ~= note.velocity then final = nil; break end
        final = note.velocity
      end
    end
    saved = "20," .. (final and math.max(1, effectiveVelocity(final, gain)) or "") .. ",0,beats,,"
  end
  local fields = r.VMKStep_CrescendoDialogWithValues(saved)
  bridge.restoreFocus()
  if not fields or fields == "" then return end
  local start, final, shape, mode, beats, seconds = fields:match("^(%d+),(%d+),(%d+),(%a+),([^,]*),([^,]*)$")
  local duration = mode == "time" and seconds or beats
  if duration then duration = duration:match("^%s*(.-)%s*$") end
  start, final, shape = tonumber(start), tonumber(final), tonumber(shape)
  if not (start and final and shape and velocityCurves[shape]
      and start >= 1 and start <= 127 and final >= 1 and final <= 127) then
    return
  end
  if r.EnumProjects(-1) ~= context.project or r.GetPlayStateEx(context.project) ~= 0
      or track ~= selectedTrack(context.project) or not r.ValidatePtr2(context.project, take, "MediaItem_Take*")
      or math.abs(r.GetCursorPositionEx(context.project) - time) >= epsilon then
    speak("The step position changed. Open Velocity crescendo again.")
    return
  end
  if itemVelocityGain(item, take) ~= gain then
    speak("Item or take volume changed. Open Velocity crescendo again.")
    return
  end
  local durationFunction
  if duration ~= "" then
    local problem
    durationFunction, problem = fadeDuration(context.project, mode, duration)
    if problem then speak(problem); return end
  end
  local focus = context.noteFocus
  context.itemScope = {take = take, item = item, track = track, layer = layer}
  context.noteFocus = nil
  local _, problem, _, matched = editNotes(context, track, time, nil,
    {start = start, final = final, curve = velocityCurves[shape], duration = durationFunction, gain = gain})
  context.itemScope, context.noteFocus = scope, focus
  if problem then speak(problem); return end
  if matched == 0 then speak("No notes in this scope.", "velocity"); return end
  local rawStart, rawFinal = storedVelocity(start, gain), storedVelocity(final, gain)
  local actualStart, actualFinal = effectiveVelocity(rawStart, gain), effectiveVelocity(rawFinal, gain)
  local savedValues = table.concat({rawStart, rawFinal, shape, mode, beats, seconds}, ",")
  r.GetSetMediaItemInfo_String(item, "P_EXT:VMKStepCrescendo", savedValues, true)
  r.MarkProjectDirty(context.project)
  local message = "Velocity curve applied to " .. matched .. " notes."
  if actualStart ~= start or actualFinal ~= final then
    message = message .. " With current item and take volume, the curve uses "
      .. actualStart .. " to " .. actualFinal .. "."
  end
  local warning = samplerVelocityWarning(track, math.min(actualStart, actualFinal),
    math.max(actualStart, actualFinal), itemNotes(take, layer))
  speak(withSamplerWarning(message, warning), "velocity")
end

local function deleteSelectedItem(context, scope)
  local item, project = scope.item, context.project
  local saved
  if not context.created[item] then
    local ok, chunk = r.GetItemStateChunk(item, "", false)
    if not ok then return "Could not preserve the item for Escape. ", true end
    saved = {track = scope.track, chunk = chunk, originals = {}}
    for index = 0, r.CountTakes(item) - 1 do
      local take = r.GetTake(item, index)
      local snapshot = context.original[take]
      if snapshot then
        local read, bytes = r.MIDI_GetAllEvts(take, "")
        if not read or bytes ~= snapshot.after then
          return "This take was edited outside Step Entry. Pause or cancel before continuing. ", true
        end
        saved.originals[index] = snapshot.bytes
      end
    end
  end
  if not context.recordUndoOpen then r.Undo_BeginBlock2(project) end
  local removed = r.DeleteTrackMediaItem(scope.track, item)
  if not context.recordUndoOpen then r.Undo_EndBlock2(project, "Delete selected MIDI item", 4) end
  if not removed then return "Could not delete the selected MIDI item. ", true end
  if saved then context.deleted[#context.deleted + 1] = saved end
  for take, snapshot in pairs(context.original) do
    if snapshot.item == item then context.original[take] = nil end
  end
  context.created[item] = nil
  context.itemScope = nil
  r.UpdateArrange()
  return "Deleted MIDI item. "
end

local function cancelEdits(context)
  local project = context.project
  if not next(context.original) and not next(context.created) and #context.deleted == 0 then return true end
  local restored = true
  if not context.recordUndoOpen then r.Undo_BeginBlock2(project) end
  for take, snapshot in pairs(context.original) do
    if r.ValidatePtr2(project, take, "MediaItem_Take*") then
      local ok, current = r.MIDI_GetAllEvts(take, "")
      if ok and current == snapshot.after and r.MIDI_SetAllEvts(take, snapshot.bytes) then
        r.UpdateItemInProject(snapshot.item)
        if r.MIDI_RefreshEditors then r.MIDI_RefreshEditors(take) end
      else
        restored = false
      end
    end
  end
  for item in pairs(context.created) do
    if r.ValidatePtr2(project, item, "MediaItem*") and
        not r.DeleteTrackMediaItem(r.GetMediaItemTrack(item), item) then
      restored = false
    end
  end
  for _, saved in ipairs(context.deleted) do
    local item = r.ValidatePtr2(project, saved.track, "MediaTrack*") and r.AddMediaItemToTrack(saved.track)
    if item and r.SetItemStateChunk(item, saved.chunk, false) then
      for index, bytes in pairs(saved.originals) do
        local take = r.GetTake(item, index)
        if not take or not r.MIDI_SetAllEvts(take, bytes) then restored = false end
      end
      r.UpdateItemInProject(item)
    else
      if item then r.DeleteTrackMediaItem(saved.track, item) end
      restored = false
    end
  end
  if context.recordUndoOpen then
    closeRecordUndo(context)
  else
    r.Undo_EndBlock2(project, "Cancel step recording", 4)
  end
  r.UpdateArrange()
  return restored
end

local function advanceDescription(context)
  if context.shapeMode then
    return shapes[context.shape].label .. (context.shapeAdvance and ". Auto-advance on" or ". Auto-advance off")
  end
  local mode = modes[context.mode]
  return mode.announcement or "Auto-advance: " .. mode.label
end

local function selectMode(context, choice)
  context.mode = choice
  context.divisions = modes[choice].divisions or context.divisions
  r.SetExtState(namespace, "advance", tostring(choice), true)
  r.SetExtState(namespace, "divisions", tostring(context.divisions), true)
end

local function popup(title, labels, bridge)
  local options = table.concat(labels, "|")
  local choice
  if r.VMKStep_TitledMenu then
    choice = r.VMKStep_TitledMenu(title, options)
  else
    gfx.init(title, 0, 0)
    gfx.x, gfx.y = 0, 0
    choice = gfx.showmenu("#" .. title .. "|" .. options) - 1
    gfx.quit()
  end
  bridge.restoreFocus()
  return choice
end

local function showSpeechMenu(bridge)
  local labels = {}
  for index, category in ipairs(speechCategories) do
    labels[index] = (speechEnabled(category.key) and "!" or "") .. category.label
  end
  local choice = popup("Osara Speech Feedback Menu", labels, bridge)
  local selected = speechCategories[choice]
  if not selected then return end

  local muted = {}
  local enable = not speechEnabled(selected.key)
  for _, category in ipairs(speechCategories) do
    local checked = category == selected and enable or category ~= selected and speechEnabled(category.key)
    if not checked then muted[#muted + 1] = category.key end
  end
  r.SetExtState(namespace, "muted speech", table.concat(muted, "|"), true)
end

local function showMenu(context, bridge)
  local labels = {}
  local entries = context.shapeMode and shapes or subdivisionOrder
  for index, entry in ipairs(entries) do
    local selected = context.shapeMode and index == context.shape
      or not context.shapeMode and entry == context.mode
    local label = context.shapeMode and entry.label or modes[entry].label
    labels[index] = (selected and "!" or "") .. label
  end
  local choice = popup(context.shapeMode and "Note Duration Menu" or "Subdivision Duration Menu", labels, bridge)
  if entries[choice] then
    if context.shapeMode then
      context.shape = choice
      r.SetExtState(namespace, "note shape", tostring(choice), true)
    else
      selectMode(context, entries[choice])
    end
    report(context, advanceDescription(context) .. ". ", "mode")
  end
end

local function execute(context, command, bridge)
  if command == "menu" then
    showMenu(context, bridge)
  elseif command == "switchMode" then
    context.shapeMode = not context.shapeMode
    r.SetExtState(namespace, "shape mode", context.shapeMode and "1" or "0", true)
    report(context, (context.shapeMode and "Note duration mode. " or "Subdivision mode. ")
      .. advanceDescription(context) .. ". ", "mode")
  elseif command == "switch" then
    if context.shapeMode then
      context.shapeAdvance = not context.shapeAdvance
      r.SetExtState(namespace, "shape advance", context.shapeAdvance and "1" or "0", true)
      report(context, advanceDescription(context) .. ". ", "mode")
      return
    end
    local nextMode = context.divisions == 8 and 5 or 4
    context.divisions = modes[nextMode].divisions
    if modes[context.mode].divisions then selectMode(context, nextMode) end
    r.SetExtState(namespace, "divisions", tostring(context.divisions), true)
    report(context, context.divisions .. " subdivisions per bar. ", "mode")
  elseif command == "selectItem" then
    toggleItemScope(context, selectedTrack(context.project), r.GetCursorPositionEx(context.project))
  elseif command == "fixedVelocity" then
    toggleFixedVelocity(context, selectedTrack(context.project))
  elseif command == "crescendo" then
    crescendo(context, selectedTrack(context.project), r.GetCursorPositionEx(context.project), bridge)
  elseif command == "transposeDown" or command == "transposeUp"
      or command == "octaveDown" or command == "octaveUp" then
    local track, time = selectedTrack(context.project), r.GetCursorPositionEx(context.project)
    local amount = ({transposeDown = -1, transposeUp = 1, octaveDown = -12, octaveUp = 12})[command]
    local count, problem, _, _, _, _, notes = editNotes(context, track, time, nil, {transpose = amount})
    local direction = amount < 0 and " down " or " up "
    local interval = math.abs(amount) == 12 and "one octave. " or "one semitone. "
    local message = count > 0 and ("Transposed " .. count .. (count == 1 and " note" or " notes")
      .. direction .. interval) or "No notes in this scope. "
    report(context, problem or message, problem and "warning" or "notes")
    if count > 0 then
      local item = context.itemScope and context.itemScope.item
        or context.lastItem
      if r.GetMediaItemInfo_Value(item, "B_MUTE") == 0 then playNotes(context.project, track, notes) end
    end
  elseif command == "focusUp" or command == "focusDown" then
    if fixedVelocity(context, selectedTrack(context.project)) then
      r.osara_outputMessage("Unavailable while using fixed velocity mode, disable first.")
      return
    end
    local direction = command == "focusDown" and 1 or -1
    if context.itemScope then
      cycleItemLayer(context, direction)
    else
      cycleNote(context, direction)
    end
  elseif command == "velocityUp" or command == "velocityDown" or command == "setVelocity" then
    adjustVelocity(context, command, bridge)
  elseif command == "delete" then
    if context.itemScope and not context.itemScope.layer then
      local message, problem = deleteSelectedItem(context, context.itemScope)
      report(context, message, problem and "warning" or "notes")
      return
    end
    local deleted, errorMessage = editNotes(context, selectedTrack(context.project),
      r.GetCursorPositionEx(context.project))
    local message = deleted == 1 and "Deleted 1 note. "
      or deleted > 1 and string.format("Deleted %d notes. ", deleted)
      or "No notes in this scope. "
    report(context, errorMessage or message, errorMessage and "warning" or "notes")
  else
    local movement, direction = command:match("^(%a+) (%-?1)$")
    if movement then
      if movement == "subdivision" and context.shapeMode then movement = "shape" end
      move(context, movement, tonumber(direction))
      return movement
    end
  end
end

local function newSession(fixedVelocities)
  local project = r.EnumProjects(-1)
  if r.GetPlayStateEx(project) ~= 0 then
    speak("Stop the transport before starting step recording.")
    return
  end
  local mode = setting("advance", 4)
  local divisions = setting("divisions", 8)
  local shape = setting("note shape", 5)
  local context = {
    project = project, created = {}, original = {}, mode = modes[mode] and mode or 4,
    divisions = validDivisions[divisions] and divisions or 8,
    shape = shapes[shape] and shape or 5,
    shapeMode = setting("shape mode", 0) == 1,
    shapeAdvance = setting("shape advance", 1) == 1,
    exactTick = mode == 3 and setting("shape mode", 0) ~= 1,
    lastItems = {}, deleted = {}, fixedVelocities = fixedVelocities,
  }
  local observedTrack = selectedTrack(project)
  if not observedTrack then
    speak("Select one track or MIDI item first.")
    return
  end
  local observedTime = r.GetCursorPositionEx(project)
  local take, startMessage = resolveTake(context, observedTrack, observedTime, false)
  if not take and startMessage ~= "No MIDI item here. " then
    speak(startMessage or "Could not start step recording here.")
    return
  end
  context.lastItem = take and r.GetMediaItemTake_Item(take)
  context.lastItems[observedTrack] = context.lastItem
  report(context, "Step recording started. "
    .. (speechEnabled("mode") and advanceDescription(context) .. ". " or ""), "session")
  local lastSequence = r.MIDI_GetRecentInputEvent(0)
  local chord

  local function observe(force, movement)
    local time = r.GetCursorPositionEx(project)
    local track = selectedTrack(project)
    local moved = math.abs(time - observedTime) >= epsilon
    local changedTrack = track ~= observedTrack
    local scope = context.itemScope
    if scope and (scope.track ~= track or not r.ValidatePtr2(project, scope.take, "MediaItem_Take*")) then
      context.itemScope = nil
    end
    if moved or changedTrack or force then
      local prefix
      if changedTrack then
        if track then
          local _, name = r.GetTrackName(track)
          prefix = string.format("Track %d, %s. ", r.GetMediaTrackInfo_Value(track, "IP_TRACKNUMBER"), name)
        else
          prefix = "Select one track. "
        end
      end
      observedTime, observedTrack = time, track
      if moved or (changedTrack and track) then
        context.noteFocus = nil
        context.exactTick = movement == "tick" or (not movement and not context.shapeMode
          and modes[context.mode].movement == "tick")
        audition(context, track, time)
      end
      report(context, prefix, track and "track" or "warning")
    end
  end

  local function finishChord(advance)
    if not chord then return end
    local time = chord.time
    local track = chord.track
    local inserted, errorMessage, prefix, _, _, _, _, replaced = editNotes(context, track, time, chord.notes)
    chord = nil
    local kind
    if context.shapeMode then
      if context.shapeAdvance then kind = "shape" end
    else
      kind = modes[context.mode].movement
    end
    if inserted > 0 and not replaced and advance and kind
      and track == selectedTrack(project)
      and math.abs(r.GetCursorPositionEx(project) - time) < epsilon then
      move(context, kind, 1)
    end
    local message = replaced and inserted > 0 and "Replaced the focused note pitch. "
      or inserted == 1 and "Inserted 1 note. "
      or inserted > 1 and string.format("Inserted %d notes. ", inserted)
      or "Those notes are already here. "
    observedTime = r.GetCursorPositionEx(project)
    observedTrack = selectedTrack(project)
    report(context, errorMessage or (prefix or "") .. message, errorMessage and "warning" or "notes")
  end

  local function receive(status, pitch, velocity)
    local channel = status % 16
    local kind = status - channel
    local key = noteKey(channel, pitch)
    if kind == 0x90 and velocity > 0 then
      context.lastVelocity = velocity
      if not chord then
        chord = { time = r.GetCursorPositionEx(project), track = selectedTrack(project),
          notes = {}, seen = {}, held = {} }
      end
      if not chord.seen[key] then
        chord.notes[#chord.notes + 1] = { channel = channel, pitch = pitch, velocity = velocity }
        chord.seen[key] = true
      end
      chord.held[key] = true
    elseif chord and (kind == 0x80 or kind == 0x90) then
      chord.held[key] = nil
      if not next(chord.held) then finishChord(true) end
    end
  end

  local function pollMIDI()
    local sequence, message, _, device = r.MIDI_GetRecentInputEvent(0)
    if sequence == 0 or sequence == lastSequence then return end
    local latest = sequence
    local events = {}
    local index = 0
    while sequence ~= 0 and sequence ~= lastSequence do
      if device % 0x10000 == virtualKeyboardDevice and #message == 3 then
        events[#events + 1] = message
      end
      index = index + 1
      sequence, message, _, device = r.MIDI_GetRecentInputEvent(index)
    end
    if sequence == 0 and lastSequence ~= 0 then
      chord = nil
      speak("MIDI input history was interrupted. Play the step again.")
    else
      for event = #events, 1, -1 do receive(events[event]:byte(1, 3)) end
    end
    lastSequence = latest
  end

  local function checkSession()
    if r.EnumProjects(-1) ~= project then
      return "Step recording paused because the project tab changed."
    end
    if r.GetPlayStateEx(context.project) ~= 0 then
      return "Step recording paused because the transport started."
    end
  end

  return {
    check = checkSession,
    poll = pollMIDI,
    observe = observe,
    finish = function() finishChord(false) end,
    endRecordUndo = function() closeRecordUndo(context) end,
    commit = function()
      closeRecordUndo(context)
      context.original, context.created, context.deleted, context.pendingVelocity = {}, {}, {}, nil
    end,
    stop = function()
      if r.EnumProjects(-1) ~= project then return false end
      local track, time = selectedTrack(project), r.GetCursorPositionEx(project)
      local current = track and scanTrack(context, track, time).take
      local item = (track and context.lastItems[track])
        or (current and r.GetMediaItemTake_Item(current)) or context.lastItem
      if item and not r.ValidatePtr2(project, item, "MediaItem*") then
        item = current and r.GetMediaItemTake_Item(current)
      end
      if not item or not r.ValidatePtr2(project, item, "MediaItem*") then return false end
      r.SetEditCurPos2(project, r.GetMediaItemInfo_Value(item, "D_POSITION"), true, false)
      report(context, "Step recording stopped. Start of MIDI item. ", "session")
      return true
    end,
    cancel = function()
      chord = nil
      local restored = cancelEdits(context)
      closeRecordUndo(context)
      return restored
    end,
    command = function(command, bridge)
      finishChord(false)
      local movement = execute(context, command, bridge)
      if movement then observe(true, movement) end
    end,
  }
end

local commands = {
  "toggle", "bar -1", "bar 1", "tick -1", "tick 1",
  "subdivision -1", "subdivision 1", "switch", "menu", "delete", "cancel",
  "switchMode", "stop", "velocityUp", "velocityDown", "setVelocity", "focusUp", "focusDown", "help",
  "fixedVelocity", "selectItem", "transposeDown", "transposeUp", "crescendo", "octaveDown", "octaveUp", "speechMenu", "toggleStepUndo",
}

local liveFXName = "Accessible MIDI Step Entry - Fixed velocity"
local inputFX = 0x1000000

local function findLiveFX(track)
  for index = 0, r.TrackFX_GetRecCount(track) - 1 do
    local fx = inputFX + index
    local ok, name = r.TrackFX_GetNamedConfigParm(track, fx, "renamed_name")
    if ok and name == liveFXName then return fx end
  end
end

local function clearSavedLiveFX(project)
  for index = 0, r.CountTracks(project) - 1 do
    local track = r.GetTrack(project, index)
    local fx = findLiveFX(track)
    while fx and r.TrackFX_Delete(track, fx) do fx = findLiveFX(track) end
  end
end

local function liveVelocityController(fixedVelocities)
  local project, track, guid, applied
  local function clear()
    if track and guid and r.ValidatePtr2(project, track, "MediaTrack*") then
      local fx = findLiveFX(track)
      if fx and r.TrackFX_GetFXGUID(track, fx) == guid then r.TrackFX_Delete(track, fx) end
    end
    project, track, guid, applied = nil, nil, nil, nil
  end
  local function update(nextProject, nextTrack)
    local input = nextTrack and math.floor(r.GetMediaTrackInfo_Value(nextTrack, "I_RECINPUT"))
    local desired = input and input >= 0 and (input & 4096) ~= 0
      and fixedVelocities[r.GetTrackGUID(nextTrack)]
    if desired and desired <= 0 then desired = nil end
    if nextProject ~= project or nextTrack ~= track or not desired then clear() end
    if not desired then return end
    project, track = nextProject, nextTrack
    local fx = findLiveFX(track)
    if not fx then
      if applied == false then return end
      fx = r.TrackFX_AddByName(track, "JS:midi/midi_velocitycontrol", true, -1)
      if fx < 0 then
        applied = false
        speak("Live fixed velocity needs REAPER's MIDI Velocity Control input effect.")
        return
      end
      fx = fx | inputFX
      if not r.TrackFX_SetNamedConfigParm(track, fx, "renamed_name", liveFXName) then
        r.TrackFX_Delete(track, fx)
        applied = false
        speak("Could not identify the live fixed velocity input effect.")
        return
      end
      applied = nil
    end
    local fxGUID = r.TrackFX_GetFXGUID(track, fx)
    if guid ~= fxGUID or applied ~= desired then
      guid = fxGUID
      if not (r.TrackFX_SetParam(track, fx, 2, desired) and r.TrackFX_SetParam(track, fx, 3, desired)) then
        clear()
        project, track, applied = nextProject, nextTrack, false
        speak("Could not set live fixed velocity.")
        return
      end
      applied = desired
    end
  end
  return update, clear
end

local function showHelp(bridge)
  bridge.showHelp()
  bridge.restoreFocus()
end

function engine.run(bridge)
  local session, pausedSession
  local fixedVelocities = {}
  for guid, value in r.GetExtState(namespace, "fixed velocities"):gmatch("({[%x%-]+})=(%-?%d+)") do
    value = tonumber(value)
    if value ~= 0 and math.abs(value) <= 127 then fixedVelocities[guid] = value end
  end
  local updateLiveVelocity, clearLiveVelocity = liveVelocityController(fixedVelocities)
  local activeProject
  r.atexit(function()
    if session then session.endRecordUndo() end
    clearLiveVelocity()
  end)
  local refreshAt = 0
  local missingAudioReported = false
  local function pause(message, category)
    session = nil
    bridge.disableEditing()
    speak(message, category or "session")
  end

  local placeholders = {}
  for index = 1, #commands do placeholders[index] = true end
  local function takeCommand()
    return select("#", bridge.poll(table.unpack(placeholders)))
  end

  local tick
  local function loop()
    if r.GetExtState(namespace, "uninstall") == "1" then return end
    local currentProject = r.EnumProjects(-1)
    local currentTrack = selectedTrack(currentProject)
    if currentProject ~= activeProject then
      clearLiveVelocity()
      clearSavedLiveFX(currentProject)
      activeProject = currentProject
    end
    updateLiveVelocity(currentProject, currentTrack)
    local fixedContext = {project = currentProject, fixedVelocities = fixedVelocities}
    if fixedVelocity(fixedContext, currentTrack) then
      bridge.enableFixedControls()
    else
      bridge.disableFixedControls()
    end
    if bridge.refreshControls and r.time_precise() >= refreshAt then
      bridge.refreshControls()
      refreshAt = r.time_precise() + 0.25
    end
    if session then
      local problem = session.check()
      if problem then
        session.commit()
        pausedSession = session
        pause(problem)
      else
        session.observe()
        session.poll()
      end
    end

    -- poll() returns one of its supplied placeholders for each command index.
    local index = takeCommand()
    while index > 0 do
      if commands[index] == "toggleStepUndo" then
        if session then session.endRecordUndo() end
        local enabled = setting("step undo", 1) == 0
        r.SetExtState(namespace, "step undo", enabled and "1" or "0", true)
        speak(enabled and "Individual step recording undo enabled."
          or "Individual step recording undo disabled. Recorded media undo enabled.", "session")
      elseif commands[index] == "speechMenu" then
        showSpeechMenu(bridge)
      elseif commands[index] == "help" then
        showHelp(bridge)
      elseif index == 1 then
        if session then
          session.finish()
          session.commit()
          pausedSession = session
          pause("Step recording paused.")
        else
          session = newSession(fixedVelocities)
          if session then
            pausedSession = nil
            bridge.enableEditing()
            if not r.VMKStep_PlayNotes and not missingAudioReported then
              missingAudioReported = true
              speak("Native note audition isn't loaded. Close and reopen REAPER to enable it.")
            end
          end
        end
      elseif commands[index] == "cancel" and session then
        local restored = session.cancel()
        pausedSession = nil
        pause(restored and "Step recording canceled. Session edits reverted."
          or "Step recording canceled. Some MIDI changes could not be restored.",
          restored and "session" or "warning")
      elseif commands[index] == "stop" then
        local target = session or pausedSession
        if target then
          if session then session.finish(); session.commit() end
          session, pausedSession = nil, nil
          bridge.disableEditing()
          if not target.stop() then speak("Step recording stopped. No MIDI item to return to.", "session") end
        end
      elseif session then
        session.command(commands[index], bridge)
      elseif (commands[index] == "focusUp" or commands[index] == "focusDown")
          and fixedVelocity(fixedContext, currentTrack) then
        r.osara_outputMessage("Unavailable while using fixed velocity mode, disable first.")
      elseif commands[index] == "fixedVelocity" then
        toggleFixedVelocity(fixedContext, currentTrack)
      elseif fixedVelocity(fixedContext, currentTrack) and (commands[index] == "velocityUp"
          or commands[index] == "velocityDown" or commands[index] == "setVelocity") then
        local divisions = setting("divisions", 8)
        local shape = setting("note shape", 5)
        fixedContext.divisions = validDivisions[divisions] and divisions or 8
        fixedContext.shape = shapes[shape] and shape or 5
        fixedContext.shapeMode = setting("shape mode", 0) == 1
        fixedContext.exactTick = not fixedContext.shapeMode and setting("advance", 4) == 3
        adjustVelocity(fixedContext, commands[index], bridge)
      end
      local project = r.EnumProjects(-1)
      if project == activeProject then updateLiveVelocity(project, selectedTrack(project)) end
      index = takeCommand()
    end

    r.defer(tick)
  end
  tick = function()
    local ok, problem = xpcall(loop, debug.traceback)
    if not ok then
      speak("Accessible MIDI Step Entry stopped. REAPER's console has the error details.")
      r.ShowConsoleMsg(tostring(problem) .. "\n")
    end
  end
  r.defer(tick)
end

return engine
