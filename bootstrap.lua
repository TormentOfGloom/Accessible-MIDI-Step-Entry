local r = reaper
local title = "Accessible MIDI Step Entry"
local namespace = title
local _, path = r.get_action_context()
local directory = path:match("^(.*[/\\])")

local function fail(message)
  r.SetExtState(namespace, "startup error", message, false)
  if r.GetExtState(namespace, "installing") ~= "1" then
    r.ShowMessageBox(message, title, 0)
  end
end

if r.GetExtState(namespace, "attached") == "1" then return end
if r.GetExtState(namespace, "installing") ~= "1" then
  os.remove(directory .. "VMK step entry - keyboard.dll.retired")
  if r.VMKStep_PlayProjectClick then
    os.remove(r.GetResourcePath() .. "/UserPlugins/reaper_vmk_step_audio-x64.dll.retired")
  end
end
if not r.osara_outputMessage then
  fail("OSARA must be loaded before starting step entry.")
  return
end
if not r.MIDI_GetRecentInputEvent or not package.loadlib then
  fail("This REAPER build cannot load the step entry integration.")
  return
end

local loaded, engine = pcall(dofile, directory .. "VMK step entry - engine.lua")
if not loaded then
  fail("Could not load the step entry engine.\n" .. tostring(engine))
  return
end
local bridge = {}
local filename = directory .. "VMK step entry - keyboard.dll"
for _, export in ipairs({"attach", "detach", "poll", "enableEditing", "disableEditing", "restoreFocus", "refreshControls", "showHelp", "enableFixedControls", "disableFixedControls"}) do
  local callback, errorMessage = package.loadlib(filename, export)
  if not callback then
    fail("Could not load the Windows keyboard bridge.\n" .. tostring(errorMessage))
    return
  end
  bridge[export] = callback
end
if not bridge.attach(true) then
  fail("Could not attach the keyboard bridge to this REAPER window.")
  return
end

r.DeleteExtState(namespace, "startup error", false)
r.SetExtState(namespace, "attached", "1", false)
r.atexit(function()
  bridge.detach()
  r.DeleteExtState(namespace, "attached", false)
end)
engine.run(bridge)
