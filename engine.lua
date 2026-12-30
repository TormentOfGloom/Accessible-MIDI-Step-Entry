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
}
local subdivisionOrder = {1, 2, 3, 4, 6, 5, 7, 8, 9}
local validDivisions = {
  [8] = true, [12] = true, [16] = true, [24] = true, [32] = true, [64] = true,
}
local shapes = {}
for index, name in ipairs({"Whole", "Half", "Quarter", "Eighth", "Sixteenth", "Thirty-second"}) do
  local quarters = 4 / 2 ^ (index - 1)
  shapes[#shapes + 1] = {label = name .. " note", quarters = quarters}
  shapes[#shapes + 1] = {label = "Dotted " .. name:lower() .. " note", quarters = quarters * 1.5}
end

local function speak(message)
  r.osara_outputMessage(message)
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
    elseif math.abs(itemEnd - time) < epsilon and context.created[item] then
      scan.extend = item
    end
  end
  if scan.overlap then scan.take = scan.selectedCount == 1 and scan.selected or nil end
  return scan
end

local function extendItem(project, item, limit)
  local first = r.GetMediaItemInfo_Value(item, "D_POSITION")
  if not r.MIDI_SetItemExtents(item, r.TimeMap2_timeToQN(project, first),
      r.TimeMap2_timeToQN(project, limit)) then return false end
  r.UpdateItemInProject(item)
  r.Undo_OnStateChange_Item(project, "Extend MIDI item for step recording", item)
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
        if extendItem(project, item, scan.limit) then return r.GetActiveTake(item) end
      end
    end
    return scan.take
  end
  if scan.overlap then return nil, "Select one of the overlapping MIDI items. " end
  if scan.covered then return nil, "This position is occupied by an audio or empty item. " end
  if not create then return nil, "No MIDI item here. " end
  if scan.limit <= time + epsilon then return nil, "There is no room for a MIDI item here. " end

  if scan.extend and extendItem(project, scan.extend, scan.limit) then
    return r.GetActiveTake(scan.extend)
  end
  r.Undo_BeginBlock2(project)
  local item = r.CreateNewMIDIItemInProj(track, time, scan.limit, false)
  if item then
    context.created[item] = track
    r.SetMediaItemInfo_Value(item, "B_LOOPSRC", 0)
    r.SelectAllMediaItems(project, false)
    r.SetMediaItemSelected(item, true)
    r.UpdateArrange()
  end
  r.Undo_EndBlock2(project, "Create MIDI item for step recording", item and 4 or 0)
  if not item then return nil, "Could not create a MIDI item here. " end
  return r.GetActiveTake(item), "Created a MIDI item. "
end

local function ticksPerQuarter()
  return r.SNM_GetIntConfigVar and math.max(1, r.SNM_GetIntConfigVar("miditicksperbeat", 960)) or 960
end

local function report(context, prefix)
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
    speak(string.format("%s%s. %s.", prefix or "", ruler, shapes[context.shape].label))
    return
  end
  local ticks = offset == 0 and "" or string.format(", plus %d MIDI ticks", offset)
  speak(string.format("%s%s. Subdivision %d of %d%s.", prefix or "", ruler,
    index + 1, context.divisions, ticks))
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

local function cycleNote(context, direction)
  local track, time = selectedTrack(context.project), r.GetCursorPositionEx(context.project)
  local notes, take, item = notesAtCursor(context, track, time)
  if #notes == 0 then context.noteFocus = nil; speak("No notes at this step."); return end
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
      note.pitch, note.velocity, note.muted and ", muted" or ""))
    previewGroup(context, track, item, {note})
  else
    context.noteFocus = nil
    speak("All notes at this step.")
    previewGroup(context, track, item, notes)
  end
end

local function audition(context, track, time)
  if r.VMKStep_PlayProjectClick or r.VMKStep_PlayClick then
    local settings = metronomeSettings(context)
    local voice = metronomeVoice(context, time, settings)
    if voice and voice ~= 0 then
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

local function changed(context, description)
  r.MIDI_Sort(context.take)
  r.UpdateItemInProject(context.item)
  r.Undo_OnStateChange_Item(context.project, description, context.item)
  if r.MIDI_RefreshEditors then r.MIDI_RefreshEditors(context.take) end
end

local function noteKey(channel, pitch)
  return channel * 128 + pitch
end

local function clampVelocity(value)
  return math.max(1, math.min(127, value))
end

local function editNotes(context, track, time, notes, velocityChange)
  local shapeEnd = notes and context.shapeMode
    and (r.TimeMap2_timeToQN(context.project, time) + shapes[context.shape].quarters) or nil
  local take, message = resolveTake(context, track, time, notes ~= nil, shapeEnd)
  if not take then return 0, message end
  local target = { project = context.project, take = take, item = r.GetMediaItemTake_Item(take) }
  local start, limit = editRange(target, time)
  if not start then return 0, limit end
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
  local group = notesAtCursor(context, track, time)
  local focus = focusedIndex(context, group, take, time)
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
      elseif velocityChange then
        matched = matched + 1
        local velocity = velocityChange.value or clampVelocity(note.velocity + velocityChange.delta)
        if velocity ~= note.velocity then
          if r.MIDI_SetNote(take, note.index, nil, nil, nil, nil, nil, nil, velocity, true) then
            affected = affected + 1
          else
            velocity = note.velocity
          end
        end
        lowest, highest = math.min(lowest, velocity), math.max(highest, velocity)
        if not note.muted then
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
          note.channel, note.pitch, override or note.velocity, true) then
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
    changed(target, replacing and "Replace step note pitch" or notes and "Step record MIDI notes"
      or velocityChange and "Adjust step note velocity" or "Delete MIDI notes at step cursor")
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
  local take, problem = resolveTake(context, track, time, false)
  local current
  if take then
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
    local ok, value = r.GetUserInputs(namespace, 1, "Velocity at cursor (1 to 127)", tostring(current or base))
    bridge.restoreFocus()
    if not ok then return end
    local number = tonumber(value)
    if not number or number % 1 ~= 0 or number < 1 or number > 127 then
      speak("Enter a whole velocity from 1 to 127.")
      return
    end
    if r.EnumProjects(-1) ~= project or selectedTrack(project) ~= track
        or math.abs(r.GetCursorPositionEx(project) - time) >= epsilon then
      speak("The step position changed. Set velocity again.")
      return
    end
    change = {value = number}
  else
    change = {delta = command == "velocityUp" and 10 or -10}
  end
  if current then
    local _, errorMessage, _, matched, lowest, highest, notes = editNotes(context, track, time, nil, change)
    if errorMessage then report(context, errorMessage); return end
    if matched > 0 then
      local values = lowest == highest and tostring(lowest) or (lowest .. " to " .. highest)
      report(context, "Velocity " .. values .. ". ")
      if take and r.GetMediaItemInfo_Value(r.GetMediaItemTake_Item(take), "B_MUTE") == 0 then
        playNotes(project, track, notes)
      end
    end
  else
    local value = change.value or clampVelocity(base + change.delta)
    context.pendingVelocity = {track = track, time = time, value = value}
    report(context, "Velocity " .. value .. " for the next notes at this position. ")
  end
end

local function cancelEdits(context)
  local project = context.project
  if not next(context.original) and not next(context.created) then return true end
  local restored = true
  r.Undo_BeginBlock2(project)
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
  r.Undo_EndBlock2(project, "Cancel step recording", 4)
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

local function showMenu(context, bridge)
  local labels = {}
  local entries = context.shapeMode and shapes or subdivisionOrder
  for index, entry in ipairs(entries) do
    local selected = context.shapeMode and index == context.shape
      or not context.shapeMode and entry == context.mode
    local label = context.shapeMode and entry.label or modes[entry].label
    labels[index] = (selected and "!" or "") .. label
  end
  gfx.init(namespace .. " auto-advance", 0, 0)
  gfx.x, gfx.y = 0, 0
  local choice = gfx.showmenu(table.concat(labels, "|"))
  gfx.quit()
  bridge.restoreFocus()
  if entries[choice] then
    if context.shapeMode then
      context.shape = choice
      r.SetExtState(namespace, "note shape", tostring(choice), true)
    else
      selectMode(context, entries[choice])
    end
    report(context, advanceDescription(context) .. ". ")
  end
end

local function execute(context, command, bridge)
  if command == "menu" then
    showMenu(context, bridge)
  elseif command == "switchMode" then
    context.shapeMode = not context.shapeMode
    r.SetExtState(namespace, "shape mode", context.shapeMode and "1" or "0", true)
    report(context, (context.shapeMode and "Note duration mode. " or "Subdivision mode. ")
      .. advanceDescription(context) .. ". ")
  elseif command == "switch" then
    if context.shapeMode then
      context.shapeAdvance = not context.shapeAdvance
      r.SetExtState(namespace, "shape advance", context.shapeAdvance and "1" or "0", true)
      report(context, advanceDescription(context) .. ". ")
      return
    end
    local nextMode = context.divisions == 8 and 5 or 4
    context.divisions = modes[nextMode].divisions
    if modes[context.mode].divisions then selectMode(context, nextMode) end
    r.SetExtState(namespace, "divisions", tostring(context.divisions), true)
    report(context, context.divisions .. " subdivisions per bar. ")
  elseif command == "focusUp" or command == "focusDown" then
    cycleNote(context, command == "focusDown" and 1 or -1)
  elseif command == "velocityUp" or command == "velocityDown" or command == "setVelocity" then
    adjustVelocity(context, command, bridge)
  elseif command == "delete" then
    local deleted, errorMessage = editNotes(context, selectedTrack(context.project),
      r.GetCursorPositionEx(context.project))
    local message = deleted == 1 and "Deleted 1 note. "
      or deleted > 1 and string.format("Deleted %d notes. ", deleted)
      or "No notes start here. "
    report(context, errorMessage or message)
  else
    local movement, direction = command:match("^(%a+) (%-?1)$")
    if movement then
      if movement == "subdivision" and context.shapeMode then movement = "shape" end
      move(context, movement, tonumber(direction))
      return movement
    end
  end
end

local function newSession()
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
    lastItems = {},
  }
  local observedTrack = selectedTrack(project)
  if not observedTrack then
    speak("Select one track or MIDI item first.")
    return
  end
  local observedTime = r.GetCursorPositionEx(project)
  local take, startMessage = resolveTake(context, observedTrack, observedTime, true)
  if not take then
    speak(startMessage or "Could not start step recording here.")
    return
  end
  context.lastItem = r.GetMediaItemTake_Item(take)
  context.lastItems[observedTrack] = context.lastItem
  report(context, (startMessage or "") .. "Step recording started. "
    .. advanceDescription(context) .. ". ")
  local lastSequence = r.MIDI_GetRecentInputEvent(0)
  local chord

  local function observe(force, movement)
    local time = r.GetCursorPositionEx(project)
    local track = selectedTrack(project)
    local moved = math.abs(time - observedTime) >= epsilon
    local changedTrack = track ~= observedTrack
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
      report(context, prefix)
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
    report(context, errorMessage or (prefix or "") .. message)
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
    commit = function()
      context.original, context.created, context.pendingVelocity = {}, {}, nil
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
      report(context, "Step recording stopped. Start of MIDI item. ")
      return true
    end,
    cancel = function()
      chord = nil
      return cancelEdits(context)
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
}

local function showHelp(bridge)
  bridge.showHelp()
  bridge.restoreFocus()
end

function engine.run(bridge)
  local session, pausedSession
  local refreshAt = 0
  local missingAudioReported = false
  local function pause(message)
    session = nil
    bridge.disableEditing()
    speak(message)
  end

  local placeholders = {}
  for index = 1, #commands do placeholders[index] = true end
  local function takeCommand()
    return select("#", bridge.poll(table.unpack(placeholders)))
  end

  local tick
  local function loop()
    if r.GetExtState(namespace, "uninstall") == "1" then return end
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
      if commands[index] == "help" then
        showHelp(bridge)
      elseif index == 1 then
        if session then
          session.finish()
          session.commit()
          pausedSession = session
          pause("Step recording paused.")
        else
          session = newSession()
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
          or "Step recording canceled. Some MIDI changes could not be restored.")
      elseif commands[index] == "stop" then
        local target = session or pausedSession
        if target then
          if session then session.finish(); session.commit() end
          session, pausedSession = nil, nil
          bridge.disableEditing()
          if not target.stop() then speak("Step recording stopped. No MIDI item to return to.") end
        end
      elseif session then
        session.command(commands[index], bridge)
      end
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
