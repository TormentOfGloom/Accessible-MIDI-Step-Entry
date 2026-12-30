-- @description Install Accessible MIDI Step Entry
local r = reaper
local _, path = r.get_action_context()
local directory = path:match("^(.*[/\\])")
local files = dofile(directory .. "install-files.lua")
local title = files.title

local function info(message)
  r.ShowMessageBox(message, title, 0)
end

if r.GetOS() ~= "Win64" or not package.loadlib or not r.MIDI_GetRecentInputEvent then
  info("This bundle requires 64-bit REAPER for Windows with the recent MIDI input API.")
  return
end
if not r.osara_outputMessage then
  info("Load OSARA before installing Accessible MIDI Step Entry.")
  return
end
if r.GetExtState(title, "uninstall") == "1" then
  info("Let the uninstall finish before running setup.")
  return
end
if files.read(files.disabledAudio) or files.read(files.keyboard .. ".uninstall")
    or files.read(files.audio .. ".uninstall") then
  info("Restart REAPER so the previous build's automatic cleanup can finish before installing again.")
  return
end
if r.GetExtState(title, "installing") == "1" then
  info("Setup is already running.")
  return
end

local startup = files.read(files.startup)
local newStartup, problem = files.addStartup(startup)
if not newStartup then info(problem); return end
local previousInstall = startup and startup:find(files.marker, 1, true)
local active = r.GetExtState(title, "attached") == "1"
local updates = {}
local audioChanged = false

local function addUpdate(target, content, original)
  if original == content then return end
  updates[#updates + 1] = {path = target, content = content, original = original,
    stage = target .. ".update", backup = target .. ".retired"}
  if target == files.audio then audioChanged = true end
end

for _, entry in ipairs(files.installed) do
  local target = files.target(entry)
  local content, errorMessage = files.read(directory .. entry[1])
  if not content then
    info("Could not read the setup bundle.\n" .. tostring(errorMessage))
    return
  end
  local original = files.read(target)
  if original and original ~= content and not previousInstall then
    info("An existing file is outside the registered Step Entry install.\n" .. target)
    return
  end
  addUpdate(target, content, original)
end
addUpdate(files.startup, newStartup, startup)

local function ready(updated, restart)
  local opening = updated and "Accessible MIDI Step Entry was installed or updated."
    or "Accessible MIDI Step Entry is already up to date."
  local restartMessage = restart
    and "Save your project, then fully close and reopen REAPER to load the native audio extension."
    or "If a new shortcut or audio preview is unavailable, save your project and close and reopen REAPER."
  info(opening .. "\n\nFocus the Virtual MIDI Keyboard. Press Enter to start or pause step recording, "
    .. "or F1 for shortcuts and examples.\n\n" .. restartMessage
    .. "\n\nTo remove it, run Uninstall Accessible MIDI Step Entry from the Main Action List.")
end

if #updates == 0 and active then
  r.AddRemoveReaScript(false, 0, path, true)
  ready(false, not r.VMKStep_PlayNotes)
  return
end

local staged = {}
local function removeStages()
  for _, file in ipairs(staged) do os.remove(file) end
end
for _, record in ipairs(updates) do
  if files.read(record.stage) then
    removeStages()
    info("Setup found an unfinished update file:\n" .. record.stage)
    return
  end
  if files.read(record.backup) and not os.remove(record.backup) then
    removeStages()
    info("A previous Step Entry DLL is still in use. Save your project, restart REAPER, and run Setup again.")
    return
  end
  staged[#staged + 1] = record.stage
  local ok, errorMessage = files.write(record.stage, record.content)
  if not ok or files.read(record.stage) ~= record.content then
    removeStages()
    info("Could not stage the update.\n" .. record.path .. "\n" .. tostring(errorMessage or "Verification failed."))
    return
  end
end

r.SetExtState(title, "installing", "1", false)
if active then r.SetExtState(title, "uninstall", "1", false) end
local deadline = r.time_precise() + 5

local function clearFlags()
  for _, key in ipairs({"installing", "uninstall", "startup error"}) do
    r.DeleteExtState(title, key, false)
  end
end

local function rollback(message)
  local failures = {}
  for index = #updates, 1, -1 do
    local record = updates[index]
    local ok = true
    if record.swapped then
      ok = os.remove(record.path)
      if not ok then ok = os.rename(record.path, record.stage) end
    end
    if record.backedUp and ok then ok = os.rename(record.backup, record.path) end
    if not ok then failures[#failures + 1] = record.path end
  end
  removeStages()
  clearFlags()
  if not previousInstall then
    r.AddRemoveReaScript(false, 0, files.start, true)
    r.AddRemoveReaScript(false, 0, files.uninstall, true)
  elseif active and #failures == 0 then
    local start = r.AddRemoveReaScript(true, 0, files.start, true)
    if start > 0 then r.Main_OnCommand(start, 0) end
  end
  if #failures > 0 then
    message = message .. "\n\nSetup kept the backups for these files:\n" .. table.concat(failures, "\n")
  end
  info(message)
end

local function apply()
  if r.GetExtState(title, "attached") == "1" then
    if r.time_precise() < deadline then r.defer(apply); return end
    removeStages()
    clearFlags()
    info("Step Entry is still busy. Close any Step Entry dialog and run Setup again.")
    return
  end
  r.DeleteExtState(title, "uninstall", false)
  for _, record in ipairs(updates) do
    if files.read(record.path) ~= record.original then
      rollback("A file changed while Setup was preparing the update:\n" .. record.path)
      return
    end
    if record.original then
      local ok, errorMessage = os.rename(record.path, record.backup)
      if not ok then rollback("Could not back up " .. record.path .. "\n" .. tostring(errorMessage)); return end
      record.backedUp = true
    end
    local ok, errorMessage = os.rename(record.stage, record.path)
    if not ok then rollback("Could not install " .. record.path .. "\n" .. tostring(errorMessage)); return end
    record.swapped = true
  end

  local start = r.AddRemoveReaScript(true, 0, files.start, true)
  local uninstall = r.AddRemoveReaScript(true, 0, files.uninstall, true)
  if start == 0 or uninstall == 0 then
    rollback("REAPER could not register the start or uninstall action.")
    return
  end
  r.Main_OnCommand(start, 0)
  if r.GetExtState(title, "attached") ~= "1" then
    local errorMessage = r.GetExtState(title, "startup error")
    rollback(errorMessage ~= "" and errorMessage or "The integration did not start.")
    return
  end

  clearFlags()
  for _, record in ipairs(updates) do
    if record.backedUp then os.remove(record.backup) end
  end
  files.unregisterLegacy()
  r.AddRemoveReaScript(false, 0, path, true)
  ready(#updates > 0, audioChanged or not r.VMKStep_PlayNotes)
end

r.defer(apply)
