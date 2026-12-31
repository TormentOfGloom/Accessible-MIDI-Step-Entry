-- @description Uninstall Accessible MIDI Step Entry
local r = reaper
local _, path = r.get_action_context()
local directory = path:match("^(.*[/\\])")
local helper = directory .. "install-files.lua"
local file = io.open(helper, "rb")
if file then file:close() else helper = directory .. "VMK step entry - install files.lua" end
local files = dofile(helper)
local title = files.title

local function fail(message)
  r.DeleteExtState(title, "uninstall", false)
  r.ShowMessageBox(message, title, 0)
end

local startup = files.read(files.startup)
local restored, problem, createdStartup = files.stripStartup(startup or "")
if not restored then
  fail(problem)
  return
end
if startup and startup ~= restored then
  local ok, errorMessage
  if restored == "" and createdStartup then
    ok, errorMessage = os.remove(files.startup)
  else
    ok, errorMessage = files.write(files.startup, restored)
  end
  if not ok then
    fail("Could not remove the startup entry.\n" .. tostring(errorMessage))
    return
  end
end

r.SetExtState(title, "uninstall", "1", false)
if r.GetExtState(title, "running") == "1" then
  r.SetExtState(title, "pause", "1", false)
end
local deadline = r.time_precise() + 5

local function remove()
  local busy = r.GetExtState(title, "attached") == "1" or r.GetExtState(title, "running") == "1"
  if busy then
    if r.time_precise() < deadline then
      r.defer(remove)
    else
      fail("The step entry listener is still running. Close its menu or any open dialog and run Uninstall again.")
    end
    return
  end

  local pending = false
  for _, dll in ipairs({files.keyboard, files.audio, files.disabledAudio, files.retiredAudio,
      files.keyboard .. ".uninstall", files.keyboard .. ".retired", files.audio .. ".uninstall"}) do
    if files.read(dll) and not os.remove(dll) then
      if not pending then
        local ok, errorMessage = files.scheduleCleanup()
        if not ok then
          fail("Could not schedule cleanup of the locked Step Entry files.\n" .. tostring(errorMessage))
          return
        end
        pending = true
      end
      if dll == files.keyboard or dll == files.audio then
        local ok, errorMessage = os.rename(dll, dll .. ".uninstall")
        if not ok then
          fail("Windows prevented Step Entry from retiring this file:\n" .. dll .. "\n"
            .. tostring(errorMessage))
          return
        end
      end
    end
  end

  r.AddRemoveReaScript(false, 0, files.start, true)
  files.unregisterLegacy()
  for _, entry in ipairs(files.installed) do
    local target = files.target(entry)
    if target ~= files.uninstall and target ~= helper and files.read(target) then
      local ok, errorMessage = os.remove(target)
      if not ok then
        fail("Could not remove " .. target .. ".\n" .. tostring(errorMessage))
        return
      end
    end
  end
  local installedHelper = files.scripts .. "VMK step entry - install files.lua"
  if helper == installedHelper and files.read(helper) then
    local ok, errorMessage = os.remove(helper)
    if not ok then
      fail("Could not remove the installer support file.\n" .. tostring(errorMessage))
      return
    end
  end
  if files.read(files.uninstall) then
    local ok, errorMessage = os.remove(files.uninstall)
    if not ok then
      fail("Could not remove the uninstall script.\n" .. tostring(errorMessage))
      return
    end
  end
  r.AddRemoveReaScript(false, 0, files.uninstall, true)
  if path ~= files.uninstall then r.AddRemoveReaScript(false, 0, path, true) end

  for _, key in ipairs({"advance", "divisions", "note shape", "shape mode", "shape advance", "fixed velocities", "muted speech", "step undo"}) do
    r.DeleteExtState(title, key, true)
  end
  for _, key in ipairs({"attached", "installing", "startup error", "running", "pause", "commands", "uninstall"}) do
    r.DeleteExtState(title, key, false)
  end
  files.say(pending and "Accessible MIDI Step Entry uninstalled. REAPER will remove the retired DLL files automatically on a later launch."
    or "Accessible MIDI Step Entry uninstalled.")
end

r.defer(remove)
