local r = reaper
local files = {}
files.title = "Accessible MIDI Step Entry"
files.scripts = r.GetResourcePath() .. "/Scripts/"
files.audio = r.GetResourcePath() .. "/UserPlugins/reaper_vmk_step_audio-x64.dll"
files.disabledAudio = files.audio .. ".disabled"
files.retiredAudio = files.audio .. ".retired"
files.keyboard = files.scripts .. "VMK step entry - keyboard.dll"
files.cleanupMarker = "-- BEGIN Accessible MIDI Step Entry pending cleanup"
files.installed = {
  {"engine.lua", "VMK step entry - engine.lua"},
  {"vmk_bridge.dll", "VMK step entry - keyboard.dll"},
  {"install-files.lua", "VMK step entry - install files.lua"},
  {"uninstall.lua", "VMK step entry - uninstall.lua"},
  {"bootstrap.lua", "VMK step entry - start.lua"},
}
files.installed[#files.installed + 1] = {"reaper_vmk_step_audio-x64.dll", "reaper_vmk_step_audio-x64.dll"}
function files.target(entry)
  return entry[2] == "reaper_vmk_step_audio-x64.dll" and files.audio or files.scripts .. entry[2]
end
files.start = files.scripts .. "VMK step entry - start.lua"
files.uninstall = files.scripts .. "VMK step entry - uninstall.lua"
files.startup = files.scripts .. "__startup.lua"
files.marker = "-- BEGIN Accessible MIDI Step Entry integration"
files.block = files.marker .. "\n" .. [=[
do
  local file = reaper.GetResourcePath() .. "/Scripts/VMK step entry - start.lua"
  local action = reaper.AddRemoveReaScript(true, 0, file, true)
  if action > 0 then reaper.Main_OnCommand(action, 0) end
end
-- END Accessible MIDI Step Entry integration
]=]
files.createdBlock = files.block:gsub("\ndo\n", "\n-- This integration created __startup.lua.\ndo\n", 1)

function files.read(path)
  local file, problem = io.open(path, "rb")
  if not file then return nil, problem end
  local data = file:read("*a")
  file:close()
  return data
end

function files.write(path, content)
  local file, problem = io.open(path, "wb")
  if not file then return nil, problem end
  local ok, writeError = file:write(content)
  local closed, closeError = file:close()
  if not ok or not closed then return nil, writeError or closeError end
  return true
end

local function findBlock(startup)
  for index, block in ipairs({files.block, files.createdBlock}) do
    local first, last = startup:find(block, 1, true)
    if not first then first, last = startup:find(block:gsub("\n", "\r\n"), 1, true) end
    if first then return first, last, index == 2 end
  end
end

function files.stripStartup(startup)
  local first, last, created = findBlock(startup)
  if not first then
    if startup:find(files.marker, 1, true) then
      return nil, "The step entry block in __startup.lua has been edited."
    end
    return startup
  end
  local prefix, suffix = startup:sub(1, first - 1), startup:sub(last + 1)
  return prefix .. suffix, nil, created
end

local function prependStartup(original, block)
  local prefix = original:match("^(\239\187\191)") or ""
  local rest = original:sub(#prefix + 1)
  local shebang = rest:match("^(#![^\n]*\n)") or ""
  return prefix .. shebang .. block .. rest:sub(#shebang + 1)
end

function files.addStartup(startup)
  local original, problem, created = files.stripStartup(startup or "")
  if not original then return nil, problem end
  return prependStartup(original, (not startup or created) and files.createdBlock or files.block)
end

function files.scheduleCleanup()
  local startup = files.read(files.startup)
  if startup and startup:find(files.cleanupMarker, 1, true) then return true end
  -- This block is self-contained because the uninstaller removes its Lua files.
  local block = files.cleanupMarker .. "\n" .. "do\n  local createdStartup = "
    .. tostring(startup == nil) .. "\n" .. [=[
  local root = reaper.GetResourcePath()
  local paths = {
    root .. "/Scripts/VMK step entry - keyboard.dll.uninstall",
    root .. "/Scripts/VMK step entry - keyboard.dll.retired",
    root .. "/UserPlugins/reaper_vmk_step_audio-x64.dll.uninstall",
    root .. "/UserPlugins/reaper_vmk_step_audio-x64.dll.disabled",
    root .. "/UserPlugins/reaper_vmk_step_audio-x64.dll.retired",
  }
  local function cleanStepEntryFiles()
    for _, path in ipairs(paths) do
      local file = io.open(path, "rb")
      if file then
        file:close()
        if not os.remove(path) then return end
      end
    end
    local path = root .. "/Scripts/__startup.lua"
    local file = io.open(path, "rb")
    if not file then return end
    local startup = file:read("*a")
    file:close()
    local first = startup:find("-- BEGIN " .. "Accessible MIDI Step Entry pending cleanup", 1, true)
    local last, ending = startup:find("-- END " .. "Accessible MIDI Step Entry pending cleanup", first or 1, true)
    if not first or not last then return end
    local rest = startup:sub(ending + 1)
    local original = startup:sub(1, first - 1) .. rest:gsub("^\r?\n", "", 1)
    if original == "" and createdStartup then
      os.remove(path)
    else
      file = io.open(path, "wb")
      if file then file:write(original); file:close() end
    end
  end
  cleanStepEntryFiles()
end
-- END Accessible MIDI Step Entry pending cleanup
]=]
  return files.write(files.startup, prependStartup(startup or "", block))
end

function files.unregisterLegacy()
  r.AddRemoveReaScript(false, 0, files.scripts .. "Accessible MIDI Step Entry.lua", true)
  r.AddRemoveReaScript(false, 32060, files.scripts .. "Accessible MIDI Step Entry.lua", true)
  r.AddRemoveReaScript(false, 0, files.scripts .. "Accessible MIDI Step Entry setup.lua", true)
  local directory = files.scripts .. "Accessible MIDI Step Entry/"
  local names = {
    "Previous bar", "Next bar", "Previous tick", "Next tick", "Previous subdivision",
    "Next subdivision", "Switch subdivisions", "Auto-advance menu", "Delete notes at cursor",
  }
  for _, name in ipairs(names) do
    r.AddRemoveReaScript(false, 0, directory .. "Step entry - " .. name .. ".lua", true)
  end
  r.AddRemoveReaScript(false, 0, directory .. "Step entry listener.lua", true)
end

function files.say(message)
  if r.osara_outputMessage then
    r.osara_outputMessage(message)
  else
    r.ShowMessageBox(message, files.title, 0)
  end
end

return files
