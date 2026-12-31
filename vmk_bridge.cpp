#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <commctrl.h>

#include <algorithm>
#include <array>
#include <cwchar>

namespace {
// The enum values are also the number of Lua arguments returned by poll().
enum Key {
  Toggle = 1, PreviousBar, NextBar, PreviousTick, NextTick,
  PreviousSubdivision, NextSubdivision, SwitchSubdivision, Menu, DeleteNotes, Cancel,
  SwitchMode, Stop, VelocityUp, VelocityDown, SetVelocity, FocusUp, FocusDown, Help,
  FixedVelocity, SelectItem, TransposeDown, TransposeUp, Crescendo, OctaveDown, OctaveUp, SpeechMenu, ToggleStepUndo
};

constexpr std::array<unsigned, 11> keys{
  VK_RETURN, VK_OEM_4, VK_OEM_6, VK_OEM_PERIOD, VK_OEM_2,
  VK_OEM_1, VK_OEM_7, VK_OEM_5, VK_OEM_3, VK_DELETE, VK_ESCAPE
};
std::array<int, 128> commands{};
std::array<bool, 256> consumed{};
unsigned head = 0, tail = 0;
bool editing = false;
bool fixedControls = false;
HHOOK hook = nullptr;
HWND keyboardFocus = nullptr;
HWND velocityHost = nullptr;
HWND velocityButton = nullptr;
constexpr UINT_PTR velocityControl = 0xA350;

bool windowClass(HWND window, const wchar_t* expected) {
  wchar_t name[64]{};
  return GetClassNameW(window, name, 64) > 0 && _wcsicmp(name, expected) == 0;
}

BOOL CALLBACK findKeyboardControl(HWND child, LPARAM result) {
  if (!windowClass(child, L"REAPERvkbctl")) return TRUE;
  *reinterpret_cast<bool*>(result) = true;
  return FALSE;
}

bool inKeyboard(HWND window) {
  if (!window || windowClass(window, L"Edit") || windowClass(window, L"ComboBox")
      || windowClass(window, L"ComboLBox") || windowClass(window, L"Button")) {
    return false;
  }
  for (HWND ancestor = window; ancestor; ancestor = GetAncestor(ancestor, GA_PARENT)) {
    if (windowClass(ancestor, L"REAPERvkbctl")) return true;
    if (windowClass(ancestor, L"REAPERwnd")) return false;
    if (windowClass(ancestor, L"#32770")) {
      bool containsKeyboard = false;
      EnumChildWindows(ancestor, findKeyboardControl, reinterpret_cast<LPARAM>(&containsKeyboard));
      if (containsKeyboard) return true;
      wchar_t title[64]{};
      GetWindowTextW(ancestor, title, 64);
      return _wcsicmp(title, L"Virtual MIDI Keyboard") == 0;
    }
  }
  return false;
}

int commandFor(WPARAM key) {
  for (size_t index = 0; index < keys.size(); ++index) {
    if (key == keys[index]) return static_cast<int>(index) + 1;
  }
  return 0;
}

bool down(int key) { return (GetKeyState(key) & 0x8000) != 0; }

int stepCommand(unsigned key) {
  if (down(VK_MENU) || down(VK_LWIN) || down(VK_RWIN)) return 0;
  if (down(VK_CONTROL)) {
    if (!down(VK_SHIFT)) return key == VK_OEM_3 ? SpeechMenu : 0;
    if (key == 'V') return Crescendo;
    if (key == VK_LEFT) return OctaveDown;
    if (key == VK_RIGHT) return OctaveUp;
    return 0;
  }
  if (down(VK_SHIFT)) {
    if (key == VK_OEM_3) return SetVelocity;
    if (key == 'V') return FixedVelocity;
    if (key == 'A') return SelectItem;
    if (key == VK_LEFT) return TransposeDown;
    if (key == VK_RIGHT) return TransposeUp;
    if (key == VK_PRIOR) return FocusUp;
    if (key == VK_NEXT) return FocusDown;
    return key == VK_RETURN ? Stop : 0;
  }
  if (key == VK_BACK) return SwitchMode;
  if (key == VK_PRIOR) return VelocityUp;
  if (key == VK_NEXT) return VelocityDown;
  if (key == VK_F1) return Help;
  if (key == VK_F2) return ToggleStepUndo;
  return commandFor(key);
}

void enqueue(int command) {
  const unsigned next = (tail + 1) % commands.size();
  if (next != head) {
    commands[tail] = command;
    tail = next;
  }
}

LRESULT CALLBACK velocityEvents(HWND host, UINT message, WPARAM wParam, LPARAM lParam,
    UINT_PTR id, DWORD_PTR) {
  if (message == WM_NCDESTROY) {
    RemoveWindowSubclass(host, velocityEvents, id);
    velocityHost = velocityButton = nullptr;
  } else if ((editing || fixedControls) && ((message == WM_COMMAND && velocityButton &&
      reinterpret_cast<HWND>(lParam) == velocityButton && HIWORD(wParam) == BN_CLICKED) ||
      (message == WM_SYSCOMMAND && (wParam & 0xfff0) == velocityControl))) {
    keyboardFocus = host;
    enqueue(SetVelocity);
    return 0;
  }
  return DefSubclassProc(host, message, wParam, lParam);
}

void removeVelocityControl() {
  if (velocityButton) DestroyWindow(velocityButton);
  if (velocityHost && IsWindow(velocityHost)) {
    RemoveWindowSubclass(velocityHost, velocityEvents, velocityControl);
    if (HMENU menu = GetSystemMenu(velocityHost, FALSE)) {
      DeleteMenu(menu, static_cast<UINT>(velocityControl), MF_BYCOMMAND);
    }
  }
  velocityHost = velocityButton = nullptr;
}

BOOL CALLBACK findKeyboardHost(HWND child, LPARAM result) {
  if (!IsWindowVisible(child) || !windowClass(child, L"REAPERvkbctl")) return TRUE;
  *reinterpret_cast<HWND*>(result) = GetParent(child);
  return FALSE;
}

BOOL CALLBACK findKeyboardWindow(HWND window, LPARAM result) {
  if (!IsWindowVisible(window)) return TRUE;
  EnumChildWindows(window, findKeyboardHost, result);
  return *reinterpret_cast<HWND*>(result) == nullptr;
}

void refreshVelocityControl() {
  HWND host = nullptr;
  EnumThreadWindows(GetCurrentThreadId(), findKeyboardWindow, reinterpret_cast<LPARAM>(&host));
  if (host != velocityHost) {
    removeVelocityControl();
    if (!host || !SetWindowSubclass(host, velocityEvents, velocityControl, 0)) return;
    velocityHost = host;
    if (HMENU menu = GetSystemMenu(host, FALSE)) {
      AppendMenuW(menu, MF_STRING, velocityControl, L"Step &velocity...");
    }
  }
  if (!host) return;
  if (velocityButton && !IsWindow(velocityButton)) velocityButton = nullptr;
  if (HMENU menu = GetSystemMenu(host, FALSE)) {
    EnableMenuItem(menu, static_cast<UINT>(velocityControl),
      MF_BYCOMMAND | ((editing || fixedControls) ? MF_ENABLED : MF_GRAYED));
  }
  RECT area{};
  GetClientRect(host, &area);
  const int height = MulDiv(20, GetDpiForWindow(host), 96);
  const int width = MulDiv(98, GetDpiForWindow(host), 96);
  const int y = area.bottom - height - 2;
  int x = area.right - width - 3;
  for (; x >= 3 && y >= 0;) {
    int nextX = x;
    for (HWND child = GetWindow(host, GW_CHILD); child; child = GetWindow(child, GW_HWNDNEXT)) {
      if (child == velocityButton || !IsWindowVisible(child)) continue;
      RECT bounds{};
      GetWindowRect(child, &bounds);
      MapWindowPoints(nullptr, host, reinterpret_cast<POINT*>(&bounds), 2);
      if (bounds.top < y + height && bounds.bottom > y && bounds.left < x + width && bounds.right > x) {
        nextX = (std::min)(nextX, static_cast<int>(bounds.left) - width - 3);
      }
    }
    if (nextX == x) break;
    x = nextX;
  }
  if (x < 3 || y < 0) {
    if (velocityButton) ShowWindow(velocityButton, SW_HIDE);
    return;
  }
  if (!velocityButton) {
    velocityButton = CreateWindowExW(0, L"BUTTON", L"Step velocity...",
      WS_CHILD | WS_TABSTOP | BS_PUSHBUTTON, x, y, width, height, host,
      reinterpret_cast<HMENU>(velocityControl), GetModuleHandleW(nullptr), nullptr);
    if (!velocityButton) return;
    auto font = SendMessageW(host, WM_GETFONT, 0, 0);
    if (!font) font = reinterpret_cast<LRESULT>(GetStockObject(DEFAULT_GUI_FONT));
    SendMessageW(velocityButton, WM_SETFONT, static_cast<WPARAM>(font), TRUE);
  }
  RECT current{};
  GetWindowRect(velocityButton, &current);
  MapWindowPoints(nullptr, host, reinterpret_cast<POINT*>(&current), 2);
  if (!IsWindowVisible(velocityButton) || current.left != x || current.top != y
      || current.right - current.left != width || current.bottom - current.top != height) {
    SetWindowPos(velocityButton, nullptr, x, y, width, height,
      SWP_NOZORDER | SWP_NOACTIVATE | SWP_SHOWWINDOW);
  }
  EnableWindow(velocityButton, editing || fixedControls);
}


constexpr wchar_t helpText[] =
  L"Use the arrow keys, Page Up, Page Down, Ctrl+Home and Ctrl+End to read. Tab moves to Close.\r\n"
  L"\r\n"
  L"Focus the Virtual MIDI Keyboard. Select a track or MIDI item and stop the transport.\r\n"
  L"Enter starts recording or keeps your edits and pauses. Shift+Enter stops and returns to the item start.\r\n"
  L"Escape cancels the current recording session and reverts its edits. F1 opens this help.\r\n"
  L"F2 toggles individual undo points for step recording. When off, use Undo Recorded media.\r\n"
  L"\r\n"
  L"Left bracket / Right bracket    Previous / next bar\r\n"
  L"Period / Slash    Previous / next MIDI tick\r\n"
  L"Semicolon / Apostrophe    Previous / next subdivision or note duration\r\n"
  L"Backspace    Switch between Subdivision and Note Duration modes\r\n"
  L"Backtick    Choose auto-advance or the note duration for the current mode\r\n"
  L"Ctrl+Backtick    Choose which events OSARA announces\r\n"
  L"Backslash    Switch 8 and 16 subdivisions, or toggle auto-advance in Note Duration mode\r\n"
  L"Delete    Delete the notes in scope, or delete the whole item when all layers are selected\r\n"
  L"Page Up / Down    Raise / lower velocity by 10, within 1 to 127\r\n"
  L"Shift+Backtick    Set an exact velocity. The VMK Step velocity button also opens this dialog.\r\n"
  L"Shift+Page Up / Down    Audition and focus one note at a time, then cycle back to All notes. In item scope, cycle by pitch and channel.\r\n"
  L"Shift+A    Toggle whole-item scope\r\n"
  L"Shift+Left / Right    Transpose the current scope by one semitone\r\n"
  L"Ctrl+Shift+Left / Right    Transpose the current scope by one octave\r\n"
  L"Shift+V    Toggle fixed velocity for live and step input on this track\r\n"
  L"Turn fixed velocity off before using Shift+Page Up or Shift+Page Down to change focus.\r\n"
  L"Ctrl+Shift+V    Apply a velocity curve to the item or focused layer\r\n"
  L"\r\n"
  L"Examples\r\n"
  L"Turn auto-advance Off to stack notes at one position. Hold VMK keys together to enter a chord.\r\n"
  L"For a dotted quarter note, press Backspace, then Backtick and select Dotted quarter note.\r\n"
  L"To change G to A in C-E-G, focus G with Shift+Page Down, then press Shift+Right twice.\r\n"
  L"To edit all snare hits, press Shift+A over the item, then focus the snare layer with Shift+Page Down.\r\n";

INT_PTR CALLBACK helpDialog(HWND dialog, UINT message, WPARAM wParam, LPARAM) {
  if (message == WM_INITDIALOG) {
    SetWindowTextW(dialog, L"Accessible MIDI Step Entry Help");
    RECT area{}, margin{0, 0, 8, 8}, buttonSize{0, 0, 55, 15};
    GetClientRect(dialog, &area);
    MapDialogRect(dialog, &margin);
    MapDialogRect(dialog, &buttonSize);
    const int x = margin.right, y = margin.bottom;
    const int buttonY = area.bottom - y - buttonSize.bottom;
    const auto instance = GetModuleHandleW(nullptr);
    auto label = CreateWindowExW(0, L"STATIC", L"Keyboard shortcuts and examples", WS_CHILD | WS_VISIBLE,
      x, y, area.right - 2*x, 2*y, dialog, nullptr, instance, nullptr);
    auto edit = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", helpText,
      WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | ES_MULTILINE | ES_AUTOVSCROLL | ES_READONLY,
      x, 3*y, area.right - 2*x, buttonY - 4*y, dialog, reinterpret_cast<HMENU>(100), instance, nullptr);
    auto close = CreateWindowExW(0, L"BUTTON", L"Close",
      WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_DEFPUSHBUTTON,
      area.right - x - buttonSize.right, buttonY, buttonSize.right, buttonSize.bottom,
      dialog, reinterpret_cast<HMENU>(IDOK), instance, nullptr);
    const auto font = reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT));
    for (HWND control : {label, edit, close}) {
      if (control) SendMessageW(control, WM_SETFONT, font, TRUE);
    }
    if (!edit || !close) { EndDialog(dialog, IDCANCEL); return TRUE; }
    SendMessageW(dialog, DM_SETDEFID, IDOK, 0);
    SetFocus(edit);
    SendMessageW(edit, EM_SETSEL, 0, 0);
    return FALSE;
  }
  if (message == WM_CLOSE ||
      (message == WM_COMMAND && (LOWORD(wParam) == IDOK || LOWORD(wParam) == IDCANCEL))) {
    EndDialog(dialog, IDCANCEL);
    return TRUE;
  }
  return FALSE;
}

LRESULT CALLBACK intercept(int code, WPARAM removed, LPARAM data) {
  if (code >= 0 && removed == PM_REMOVE) {
    auto& msg = *reinterpret_cast<MSG*>(data);
    if ((msg.message == WM_KEYDOWN || msg.message == WM_KEYUP) && msg.wParam < consumed.size()) {
      const auto vk = static_cast<unsigned>(msg.wParam);
      if (msg.message == WM_KEYUP) {
        if (consumed[vk]) msg.message = WM_NULL;
        consumed[vk] = false;
      } else {
        const bool repeat = (msg.lParam & (1L << 30)) != 0;
        if (!repeat) consumed[vk] = false;
        const int command = stepCommand(vk);
        if (command && (editing || command == Toggle || command == Stop || command == Help || command == FixedVelocity || command == SpeechMenu || command == ToggleStepUndo
                || (fixedControls && (command == SetVelocity || command == VelocityUp || command == VelocityDown
                  || command == FocusUp || command == FocusDown)))
            && inKeyboard(msg.hwnd) && inKeyboard(GetFocus())) {
          const bool repeatable = (command >= PreviousBar && command <= NextSubdivision)
            || command == VelocityUp || command == VelocityDown
            || command == TransposeDown || command == TransposeUp || command == OctaveDown || command == OctaveUp;
          if (!repeat || (consumed[vk] && repeatable)) {
            enqueue(command);
            if (command == Menu || command == SetVelocity || command == Help || command == Crescendo || command == SpeechMenu)
              keyboardFocus = GetFocus();
          }
          // Leave the repeat of a key that originally went to REAPER alone.
          if (!repeat || consumed[vk]) {
            consumed[vk] = true;
            msg.message = WM_NULL;
          }
        } else if (repeat && consumed[vk]) {
          msg.message = WM_NULL;
        }
      }
    }
  }
  return CallNextHookEx(hook, code, removed, data);
}
}

// These callbacks only return values already passed as Lua arguments. The
// bridge needs no Lua DLL, REAPER SDK, persistent config, or REAPER actions.
extern "C" __declspec(dllexport) int attach(void*) {
  if (hook) return 0;
  commands.fill(0);
  consumed.fill(false);
  head = tail = 0;
  editing = false;
  fixedControls = false;
  keyboardFocus = nullptr;
  hook = SetWindowsHookExW(WH_GETMESSAGE, intercept, nullptr, GetCurrentThreadId());
  return hook ? 1 : 0;
}

extern "C" __declspec(dllexport) int detach(void*) {
  removeVelocityControl();
  if (hook) UnhookWindowsHookEx(hook);
  hook = nullptr;
  editing = false;
  fixedControls = false;
  keyboardFocus = nullptr;
  head = tail = 0;
  return 0;
}

extern "C" __declspec(dllexport) int refreshControls(void*) {
  refreshVelocityControl();
  return 0;
}

extern "C" __declspec(dllexport) int enableFixedControls(void*) {
  fixedControls = true;
  return 0;
}

extern "C" __declspec(dllexport) int disableFixedControls(void*) {
  fixedControls = false;
  return 0;
}

extern "C" __declspec(dllexport) int enableEditing(void*) {
  editing = true;
  return 0;
}

extern "C" __declspec(dllexport) int disableEditing(void*) {
  editing = false;
  head = tail;
  return 0;
}

extern "C" __declspec(dllexport) int restoreFocus(void*) {
  if (keyboardFocus && IsWindowVisible(keyboardFocus) && inKeyboard(keyboardFocus)) {
    SetFocus(keyboardFocus);
  }
  keyboardFocus = nullptr;
  return 0;
}

extern "C" __declspec(dllexport) int poll(void*) {
  if (head == tail) return 0;
  const int command = commands[head];
  head = (head + 1) % commands.size();
  return command;
}

extern "C" __declspec(dllexport) int showHelp(void*) {
  struct EmptyDialog {
    DLGTEMPLATE header;
    WORD menu;
    WORD windowClass;
    WORD title;
  };
  alignas(DWORD) EmptyDialog layout{};
  layout.header.style = WS_POPUP | WS_CAPTION | WS_SYSMENU | DS_MODALFRAME | DS_CENTER;
  layout.header.cx = 328;
  layout.header.cy = 217;
  const HWND owner = keyboardFocus && IsWindow(keyboardFocus) ? GetAncestor(keyboardFocus, GA_ROOT) : nullptr;
  DialogBoxIndirectParamW(GetModuleHandleW(nullptr), &layout.header, owner, helpDialog, 0);
  return 0;
}
