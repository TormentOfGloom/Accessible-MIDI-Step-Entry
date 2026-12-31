# Accessible MIDI Step Entry 2.1.5 Stable

Accessible MIDI Step Entry is a keyboard-first MIDI step recorder for REAPER's Virtual MIDI Keyboard. It provides spoken position feedback, note and chord audition, and keyboard control over note length, placement, and velocity.

Requirements: 64-bit REAPER for Windows and OSARA. Release checks were run in REAPER 6.83. The punctuation shortcuts use US Windows key positions.

## Install

Extract the ZIP and keep its files together. In REAPER's Main Action List, choose ReaScript → Load, select setup.lua, and run Install Accessible MIDI Step Entry. Save your project and restart REAPER to load the native audio extension. Step Entry loads automatically on subsequent launches.

Use a separate REAPER resource profile for side-by-side testing. To update an existing Step Entry installation in the same profile, run the new bundle's Setup. It stages the files and restores the previous build if the update fails. Save and fully reopen REAPER when Setup asks you to load an updated native audio extension.

## Use

Select a track, stop the transport, and focus the stock Virtual MIDI Keyboard. Press Enter to start step recording. Step Entry records into the MIDI item at the cursor or creates one when you enter the first note in a gap. During the same session, a forward jump in empty space extends the item it created on that track. An intervening item keeps the recording regions separate. Pause and start again to begin a separate item in a gap. Press Enter again to keep the edits and pause, or Escape to revert the session's MIDI edits and remove the items it created.

Play and release VMK keys to enter notes. To enter a chord with one advance, hold the keys together before releasing them.

| Key | While step recording is active |
| --- | --- |
| F1 | Open shortcuts and examples in a read-only text box. Use the arrow keys, Page Up and Page Down to read. This also works while paused. |
| F2 | Toggle individual undo points for step recording. Turning them off groups new notes under Undo Recorded media when you pause or stop. |
| Left or right bracket | Previous or next bar |
| Period or slash | Previous or next MIDI tick |
| Semicolon or apostrophe | Previous or next subdivision or note duration |
| Backspace | Switch between Subdivision and Note Duration modes |
| Backslash | Switch between 8 and 16 subdivisions, or toggle auto-advance in Note Duration mode |
| Backtick | Open the Subdivision Duration Menu or Note Duration Menu, depending on the current mode |
| Ctrl+Backtick | Open the Osara Speech Feedback Menu. Also works while paused. |
| Shift+Enter | Keep the edits, stop step recording, and return to the start of the MIDI item |
| Page Up or Page Down | Raise or lower velocity by 10 at the cursor, within 1–127 |
| Shift+Backtick | Enter an exact velocity |
| Shift+V | Toggle fixed input velocity for the selected track |
| Shift+A | Toggle whole-item editing scope for the item at the cursor |
| Shift+Page Up or Shift+Page Down | Focus a note at the step or cycle through item layers with Shift+A active. Turn fixed velocity off first. |
| Shift+Left or Shift+Right | Transpose the current scope down or up one semitone |
| Ctrl+Shift+Left or Ctrl+Shift+Right | Transpose the current scope down or up one octave |
| Ctrl+Shift+V | Apply a velocity curve to the current item or focused layer |
| Delete | Delete notes in the current scope, or delete the item in whole-item scope |
| Escape | Cancel and revert this recording session |

The menu checks the current setting. Subdivision mode offers Off, Bar, MIDI tick, 8, 8T, 16, 16T, 32, 32T, 64 and 64T subdivisions per bar. The triplet grids use 12, 24, 48 and 96 steps per bar, respectively. Note Duration mode offers whole through thirty-second notes and their dotted counterparts. Semicolon and apostrophe move by the chosen duration in this mode. The note length also determines auto-advance when it is enabled. Existing item boundaries can shorten a note. Escape dismisses the menu.

Velocity changes apply to the current step's notes or the individually focused note. On a blank step, a velocity choice applies to the next note or chord recorded at that position. The Step velocity… button opens the exact-value dialog when there is room in the VMK's control row. The floating VMK also offers the dialog in its window menu. Shift+Backtick opens it at any window size during step recording.

Press Shift+V, then use Page Up, Page Down, Shift+Backtick, or the Step velocity… button to choose a fixed velocity from 1 to 127. These controls also work when step recording is paused and fixed velocity is enabled for the selected track. Live MIDI and newly step-recorded notes on the selected track use that value. The setting is remembered by track across REAPER restarts. Live velocity uses REAPER’s stock MIDI Velocity Control as an input effect while the mode is active on the selected track. Keep the track’s usual MIDI input, record-arm, and monitoring settings for VMK playback. When the effect is active, other live MIDI inputs routed to that track also use the fixed velocity. Toggle the mode off to remove the effect before saving a copy for use without Step Entry.

Press Shift+A over an item to edit the whole item. Use Shift+Page Up or Shift+Page Down to cycle through layers by pitch and MIDI channel and back to all layers. Returning to all layers auditions the current bar in time through the track’s instrument. Velocity edits in item mode audition the current bar and respect the focused layer. For example, focus the snare layer to adjust all snare hits in the item. Whole-item scope remains active when the cursor moves on the same track. Press Shift+A again to return to step editing. Delete removes the item if all layers are in scope, or just the layer's notes if a layer is focused. Escape can restore an item deleted during the session.

For a crescendo, press Ctrl+Shift+V and enter the starting and final velocities and choose a curve shape. The dialog recalls the last applied velocities, curve, duration unit, and Beats and Time entries for that item. On a first visit, the start is 20 and the final velocity matches the item if all its notes share one velocity. Items with mixed velocities or no notes start with a blank final field. Crescendo values reflect the MIDI velocity that reaches the instrument after Media Item Properties item volume and take volume are applied. For example, a note stored at velocity 127 plays at 71 with a single −5 dB gain adjustment. The curve writes MIDI note velocities and preserves the volume faders. If a requested endpoint is outside the range the instrument can receive at the current gain, Step Entry announces the nearest attainable endpoints. Tab to the duration unit and use Up or Down to choose Beats or Time. Tab to the duration field and enter a relative duration. In Beats, `1.3.80` means one bar, three beats and 80 MIDI ticks. In Time, `00.500` means half a second. Leave the field blank to use the entire span from the first to last onset. With an explicit duration, the fade starts at the first onset in scope and stops at the end of the entered duration or the MIDI item, whichever comes first. Notes after the fade retain their velocity. Enter whole velocities from 1 to 127. An invalid value triggers the Windows default beep and returns focus to the field. Bézier uses neutral tension.

When ReaSamplOmatic5000 has equal minimum- and maximum-velocity gains, Step Entry warns that velocity will not vary that sampler’s loudness. It also warns if the velocity falls outside the sampler’s trigger range. When an older ReaSamplOmatic5000 offers only Gain for minimum velocity, Step Entry compares it with unity gain at maximum velocity. To get a louder response from harder hits, lower Gain for minimum velocity and set Minimum velocity low enough for your quiet notes. Step Entry reads these controls without changing the plug-in settings.

Ctrl+Backtick opens the OSARA speech menu. Checked categories are spoken. Toggle a category to change it and reopen the menu to make another change. Settings are saved across REAPER restarts. Metronome and note audition audio are independent of these settings.

The shortcuts apply while the Virtual MIDI Keyboard has focus. Enter, Shift+Enter and F1 work while paused. The stock VMK note keys play as usual.

When the project metronome is enabled, each manual cursor move during recording triggers one click generated by REAPER's native click source. The preview uses the current pattern, speed, and time signature. It passes both beat faders, both click frequencies or sample paths, click length, and shape from Metronome/pre-roll settings into REAPER's click renderer. It reads a temporary copy of the live settings and deletes that copy after reading. Settings are refreshed when the dialog changes or the speed changes.

Keep custom metronome sample files with the project when moving it to another computer. If a path changes, relink that sample in REAPER's metronome settings.

Grid moves audition nearby unmuted note starts through the selected track's instrument, including slightly off-grid hits. One-tick moves use exact onsets. Delete and velocity edits use the same step grouping. Shift+Page Up and Shift+Page Down cycle through individual notes and back to all notes. While one note is focused, play one VMK key to replace its pitch while preserving the rest of the chord and the focused note's timing, channel, and velocity. Moving the cursor clears individual focus.

## Uninstall

Run VMK step entry - uninstall.lua from the Main Action List. You can also load and run uninstall.lua from this bundle. The uninstaller stops the integration, removes its installed files, action registrations and saved settings, and removes its block from the startup script. Your MIDI edits stay in the project.

If Windows still has a native component open, the uninstaller detaches Step Entry and retires the locked file. REAPER removes it automatically on a later launch after the old instance releases it. One run of the uninstaller is enough.

To remove an older installation that reports a locked DLL, load and run uninstall.lua from this bundle.

## Source

The prebuilt DLLs are included. To rebuild them, open the x64 Native Tools Command Prompt for Visual Studio in this folder and run:

```bat
cl /std:c++17 /O2 /MT /LD vmk_bridge.cpp /link /OUT:vmk_bridge.dll user32.lib comctl32.lib gdi32.lib
cl /std:c++17 /O2 /MT /LD vmk_audio.cpp /link /OUT:reaper_vmk_step_audio-x64.dll user32.lib comctl32.lib
```

The native audio extension uses the included header from the [Cockos REAPER Extension SDK](https://github.com/justinfrankel/reaper-sdk).
