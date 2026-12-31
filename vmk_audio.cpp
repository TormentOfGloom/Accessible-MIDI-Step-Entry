#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include "reaper_plugin.h"
#include <commctrl.h>

#include <algorithm>
#include <array>
#include <charconv>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

namespace {
using Register = int (*)(const char*, void*);
Register registerAPI = nullptr;
PCM_source* (*createSource)(const char*) = nullptr;
PCM_source* (*openSource)(const char*) = nullptr;
void* (*globalConfig)(const char*, int*) = nullptr;
ReaProject* (*enumProjects)(int, char*, int) = nullptr;
bool (*validPointer)(ReaProject*, void*, const char*) = nullptr;
int (*playPreview)(preview_register_t*) = nullptr;
int (*stopPreview)(preview_register_t*) = nullptr;
int (*playTrack)(ReaProject*, preview_register_t*) = nullptr;
int (*stopTrack)(ReaProject*, preview_register_t*) = nullptr;

class SourceState final : public ProjectStateContext {
public:
  explicit SourceState(std::vector<std::string> lines) : lines_(std::move(lines)) {}
  void AddLine(const char*, ...) override {}
  int GetLine(char* buffer, int size) override {
    if (index_ >= lines_.size() || size <= 0) return -1;
    const auto& line = lines_[index_++];
    std::snprintf(buffer, static_cast<size_t>(size), "%s", line.c_str());
    return 0;
  }
  INT64 GetOutputSize() override { return 0; }
  int GetTempFlag() override { return flag_; }
  void SetTempFlag(int flag) override { flag_ = flag; }
private:
  std::vector<std::string> lines_;
  size_t index_ = 0;
  int flag_ = 0;
};

using Note = std::array<unsigned char, 3>;
constexpr double midiOnset = 0.005;
constexpr double midiRelease = 0.17;
struct TimedNote { Note note; double on, off; };

class OneShot final : public PCM_source {
public:
  OneShot(std::unique_ptr<PCM_source> source, double length)
    : source_(std::move(source)), length_(length) {}
  explicit OneShot(const std::vector<TimedNote>& notes) : length_(0.22) {
    events_.reserve(notes.size() * 2);
    for (const auto& note : notes) {
      events_.push_back({note.note, note.on, true});
      events_.push_back({note.note, note.off, false});
      length_ = std::max(length_, note.off + 0.05);
    }
    std::stable_sort(events_.begin(), events_.end(), [](const auto& a, const auto& b) {
      return a.time == b.time ? !a.on && b.on : a.time < b.time;
    });
  }
  PCM_source* Duplicate() override {
    if (source_) return new OneShot(std::unique_ptr<PCM_source>(source_->Duplicate()), length_);
    auto* duplicate = new OneShot(nullptr, length_);
    duplicate->events_ = events_;
    return duplicate;
  }
  bool IsAvailable() override { return source_ ? source_->IsAvailable() : !events_.empty(); }
  const char* GetType() override { return source_ ? source_->GetType() : "MIDI"; }
  bool SetFileName(const char*) override { return false; }
  int GetNumChannels() override { return source_ ? source_->GetNumChannels() : 1; }
  double GetSampleRate() override { return source_ ? source_->GetSampleRate() : 0.0; }
  double GetLength() override { return length_; }
  PCM_source* GetSource() override { return source_.get(); }
  int PropertiesWindow(HWND) override { return 0; }
  void GetPeakInfo(PCM_source_peaktransfer_t*) override {}
  void SaveState(ProjectStateContext*) override {}
  int LoadState(const char*, ProjectStateContext*) override { return -1; }
  void Peaks_Clear(bool) override {}
  int PeaksBuild_Begin() override { return 0; }
  int PeaksBuild_Run() override { return 0; }
  void PeaksBuild_Finish() override {}
  int Extended(int call, void* first, void*, void*) override {
    if (source_ || call != PCM_SOURCE_EXT_HASMIDI) return 0;
    if (first) *static_cast<double*>(first) = midiOnset;
    return 1;
  }

  void GetSamples(PCM_source_transfer_t* block) override {
    block->samples_out = 0;
    if (block->samplerate <= 0 || block->length <= 0) return;
    if (source_) {
      const int count = static_cast<int>(std::ceil((length_ - block->time_s) * block->samplerate));
      if (count <= 0) return;
      const int requested = block->length;
      block->length = std::min(requested, count);
      source_->GetSamples(block);
      block->length = requested;
      return;
    }
    if (!block->midi_events) return;
    if (block->samples && block->nch > 0) {
      std::fill_n(block->samples, static_cast<size_t>(block->length) * block->nch, ReaSample{});
    }
    block->samples_out = block->length;
    for (const auto& event : events_) sendAt(block, event.note, event.time, event.on);
  }

private:
  void sendAt(PCM_source_transfer_t* block, const Note& note, double time, bool on) const {
    const auto offset = static_cast<int>(std::llround((time - block->time_s) * block->samplerate));
    if (offset < 0 || offset >= block->length) return;
    MIDI_event_t event{};
    event.frame_offset = offset;
    event.size = 3;
    event.midi_message[0] = static_cast<unsigned char>((on ? 0x90 : 0x80) | note[0]);
    event.midi_message[1] = note[1];
    event.midi_message[2] = on ? note[2] : 0;
    block->midi_events->AddItem(&event);
  }
  std::unique_ptr<PCM_source> source_;
  struct Event { Note note; double time; bool on; };
  std::vector<Event> events_;
  double length_;
};

struct Preview {
  Preview(ReaProject* proj, MediaTrack* track, int output, std::unique_ptr<OneShot> source, double volume)
    : project(proj), source(std::move(source)) {
    InitializeCriticalSection(&request.cs);
    request.src = this->source.get();
    request.m_out_chan = track ? -1 : output;
    request.preview_track = track;
    request.volume = volume;
    expires = GetTickCount64() + static_cast<ULONGLONG>(this->source->GetLength() * 1000) + 750;
  }
  ~Preview() {
    if (running) {
      if (!request.preview_track) {
        stopPreview(&request);
      } else {
        for (int index = 0; auto* active = enumProjects(index, nullptr, 0); ++index) {
          if (active != project) continue;
          stopTrack(project, &request);
          break;
        }
      }
    }
    DeleteCriticalSection(&request.cs);
  }
  Preview(const Preview&) = delete;
  Preview& operator=(const Preview&) = delete;
  ReaProject* project;
  std::unique_ptr<OneShot> source;
  preview_register_t request{};
  ULONGLONG expires{};
  bool running = false;
  bool phrase = false;
};

std::vector<std::unique_ptr<Preview>> previews;
bool metronomeDialogOpen = false;
int metronomeRevision = 0;
unsigned long long metronomeFingerprint = 0;

BOOL CALLBACK readMetronomeControl(HWND control, LPARAM result) {
  wchar_t className[32]{};
  GetClassNameW(control, className, 32);
  const bool combo = _wcsicmp(className, L"ComboBox") == 0;
  const bool slider = _wcsicmp(className, L"msctls_trackbar32") == 0;
  if (!combo && !slider && _wcsicmp(className, L"Edit") != 0) return TRUE;
  auto& hash = *reinterpret_cast<unsigned long long*>(result);
  auto add = [&hash](unsigned long long value) { hash = (hash ^ value) * 1099511628211ULL; };
  add(static_cast<unsigned long long>(GetDlgCtrlID(control)));
  if (combo) add(static_cast<unsigned long long>(SendMessageW(control, CB_GETCURSEL, 0, 0)));
  if (slider) add(static_cast<unsigned long long>(SendMessageW(control, WM_USER, 0, 0)));
  wchar_t value[4096]{};
  const int count = GetWindowTextW(control, value, 4096);
  for (int i = 0; i < count; ++i) add(value[i]);
  return TRUE;
}

BOOL CALLBACK findMetronomeDialog(HWND window, LPARAM result) {
  if (!IsWindowVisible(window)) return TRUE;
  wchar_t title[128]{}, className[32]{};
  GetWindowTextW(window, title, 128);
  GetClassNameW(window, className, 32);
  if (_wcsicmp(className, L"#32770") == 0 && _wcsnicmp(title, L"Metronome", 9) == 0) {
    *reinterpret_cast<HWND*>(result) = window;
    return FALSE;
  }
  return TRUE;
}

void collectPreviews() {
  const auto now = GetTickCount64();
  previews.erase(std::remove_if(previews.begin(), previews.end(), [now](const auto& preview) {
    return now >= preview->expires;
  }), previews.end());
}

void timer() {
  collectPreviews();
  HWND dialog = nullptr;
  EnumThreadWindows(GetCurrentThreadId(), findMetronomeDialog, reinterpret_cast<LPARAM>(&dialog));
  if (dialog) {
    auto fingerprint = 14695981039346656037ULL;
    EnumChildWindows(dialog, readMetronomeControl, reinterpret_cast<LPARAM>(&fingerprint));
    if (metronomeDialogOpen && fingerprint != metronomeFingerprint) ++metronomeRevision;
    metronomeFingerprint = fingerprint;
  } else if (metronomeDialogOpen) {
    ++metronomeRevision;
  }
  metronomeDialogOpen = dialog != nullptr;
}

bool metronomeAction(KbdSectionInfo*, int action, int, int, int, HWND) {
  if (action == 999 || action == 42456 || action == 42457 || action == 42458) ++metronomeRevision;
  return false;
}

int settingsRevision() { return metronomeRevision; }

bool output(ReaProject* project, MediaTrack* track, int channel, std::unique_ptr<OneShot> sound,
            double volume, bool phrase = false) {
  collectPreviews();
  if (phrase) {
    previews.erase(std::remove_if(previews.begin(), previews.end(), [project, track](const auto& preview) {
      return preview->phrase && preview->project == project && preview->request.preview_track == track;
    }), previews.end());
  }
  auto preview = std::make_unique<Preview>(project, track, channel, std::move(sound), volume);
  preview->phrase = phrase;
  preview->running = (track ? playTrack(project, &preview->request) : playPreview(&preview->request)) != 0;
  if (!preview->running) return false;
  previews.push_back(std::move(preview));
  return true;
}

std::string decimal(double value) {
  std::array<char, 64> buffer{};
  const auto result = std::to_chars(buffer.data(), buffer.data() + buffer.size(), value);
  return std::string(buffer.data(), result.ptr);
}

bool playProjectClick(ReaProject* project, int voice, const char* input, const char* sampleFile,
    double multiplier) {
  if (!project || enumProjects(-1, nullptr, 0) != project || voice < 1 || voice > 2 || !input) return false;
  if (!std::isfinite(multiplier) || multiplier <= 0) multiplier = 1;
  multiplier = std::clamp(multiplier, 0.25, 16.0);

  const std::string options(input, strnlen_s(input, 32768));
  const std::array<std::string, 4> names{"VOL ", "FREQ ", "BEATLEN ", "SAMPLES "};
  std::array<std::string, 4> lines;
  size_t start = 0;
  for (size_t index = 0; index < lines.size(); ++index) {
    const auto end = options.find('\n', start);
    if ((index + 1 < lines.size()) == (end == std::string::npos)) return false;
    auto line = options.substr(start, end == std::string::npos ? end : end - start);
    if (line.rfind(names[index], 0) != 0 || line.find('\r') != std::string::npos) return false;
    lines[index] = std::move(line);
    if (end != std::string::npos) start = end + 1;
  }
  const auto length = lines[2].substr(names[2].size());
  int beatLength = 0;
  const auto number = std::from_chars(length.data(), length.data() + length.size(), beatLength);
  if (number.ec != std::errc{} || beatLength < 0) return false;

  std::unique_ptr<PCM_source> click(createSource("CLICK"));
  if (!click) return false;
  double duration = std::max(0.025, beatLength / 1000.0 + 0.02);
  if (sampleFile && *sampleFile) {
    std::unique_ptr<PCM_source> sample(openSource(sampleFile));
    if (sample) duration = std::max(0.025, sample->GetLength() + 0.01);
  }
  // The selected voice uses its original fader, frequency, sample and shape.
  // Slow the preview source enough to give the click room before the next beat.
  const double bpm = 60.0 / (std::max(2.0, duration + 0.5) * multiplier);
  SourceState state({
    "AUTO 0", "BPM " + decimal(bpm), "BPI 2",
    lines[0], lines[1], lines[2], lines[3],
    voice == 2 ? "PATTERN 2863311530 2863311530" : "PATTERN 2863311530 2863311529",
    "MULT " + decimal(multiplier), ">"
  });
  if (click->LoadState("<SOURCE CLICK", &state) < 0) return false;
  int channel = 0;
  int size = 0;
  const auto* address = globalConfig("metronome_defout", &size);
  if (address && size == sizeof(channel)) std::memcpy(&channel, address, sizeof(channel));
  return output(project, nullptr, std::max(channel, 0),
    std::make_unique<OneShot>(std::move(click), duration), 1.0);
}

enum CurveControl { StartVelocity = 101, FinalVelocity, CurveShape, BeatMode, TimeMode, DurationLabel, Duration };
struct CurveDialogState {
  std::wstring start = L"20";
  std::wstring final;
  int shape = 0;
  bool timeMode = false;
  std::array<wchar_t, 48> beats{};
  std::array<wchar_t, 48> seconds{};
  std::string result;
};

HWND addCurveControl(HWND dialog, const wchar_t* type, const wchar_t* text, DWORD style,
    int id, int left, int top, int width, int height, DWORD exStyle = 0) {
  RECT rect{left, top, left + width, top + height};
  MapDialogRect(dialog, &rect);
  HWND control = CreateWindowExW(exStyle, type, text, WS_CHILD | WS_VISIBLE | style,
    rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top,
    dialog, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
  if (control) {
    SendMessageW(control, WM_SETFONT, SendMessageW(dialog, WM_GETFONT, 0, 0), TRUE);
  }
  return control;
}

void rememberDuration(HWND dialog, CurveDialogState& state) {
  auto& value = state.timeMode ? state.seconds : state.beats;
  GetDlgItemTextW(dialog, Duration, value.data(), static_cast<int>(value.size()));
}

void updateDurationMode(HWND dialog, CurveDialogState& state, bool timeMode) {
  state.timeMode = timeMode;
  CheckRadioButton(dialog, BeatMode, TimeMode, timeMode ? TimeMode : BeatMode);
  SetDlgItemTextW(dialog, DurationLabel, timeMode
    ? L"&Duration in seconds.milliseconds (e.g. 00.500; blank uses all notes)"
    : L"&Duration in bars.beats.ticks (e.g. 1.3.80; blank uses all notes)");
  SetDlgItemTextW(dialog, Duration, (timeMode ? state.seconds : state.beats).data());
}

INT_PTR CALLBACK curveDialog(HWND dialog, UINT message, WPARAM wParam, LPARAM param) {
  if (message == WM_INITDIALOG) {
    auto* state = reinterpret_cast<CurveDialogState*>(param);
    SetWindowLongPtrW(dialog, DWLP_USER, param);
    SetWindowTextW(dialog, L"Velocity crescendo");
    addCurveControl(dialog, L"STATIC", L"&Start velocity (1 to 127)", WS_GROUP, -1, 8, 9, 115, 10);
    HWND start = addCurveControl(dialog, L"EDIT", state->start.c_str(), WS_TABSTOP | ES_NUMBER, StartVelocity,
      129, 7, 45, 14, WS_EX_CLIENTEDGE);
    addCurveControl(dialog, L"STATIC", L"&Final velocity (1 to 127)", WS_GROUP, -1, 8, 28, 115, 10);
    addCurveControl(dialog, L"EDIT", state->final.c_str(), WS_TABSTOP | ES_NUMBER, FinalVelocity,
      129, 26, 45, 14, WS_EX_CLIENTEDGE);
    addCurveControl(dialog, L"STATIC", L"&Curve shape", WS_GROUP, -1, 8, 47, 115, 10);
    HWND shape = addCurveControl(dialog, L"COMBOBOX", L"", WS_TABSTOP | WS_VSCROLL | CBS_DROPDOWNLIST,
      CurveShape, 129, 45, 115, 92);
    for (auto name : {L"Linear", L"Square", L"Slow start/end", L"Fast start", L"Fast end", L"Bezier"}) {
      SendMessageW(shape, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(name));
    }
    SendMessageW(shape, CB_SETCURSEL, state->shape, 0);
    addCurveControl(dialog, L"STATIC", L"Duration unit", WS_GROUP, -1, 8, 65, 115, 10);
    addCurveControl(dialog, L"BUTTON", L"&Beats", WS_GROUP | WS_TABSTOP | BS_AUTORADIOBUTTON,
      BeatMode, 129, 62, 55, 15);
    addCurveControl(dialog, L"BUTTON", L"&Time", BS_AUTORADIOBUTTON, TimeMode, 187, 62, 55, 15);
    addCurveControl(dialog, L"STATIC", L"", WS_GROUP, DurationLabel, 8, 81, 240, 12);
    HWND duration = addCurveControl(dialog, L"EDIT", L"", WS_TABSTOP | ES_AUTOHSCROLL,
      Duration, 8, 94, 100, 14, WS_EX_CLIENTEDGE);
    SendMessageW(duration, EM_LIMITTEXT, state->beats.size() - 1, 0);
    updateDurationMode(dialog, *state, state->timeMode);
    addCurveControl(dialog, L"BUTTON", L"OK", WS_GROUP | WS_TABSTOP | BS_DEFPUSHBUTTON,
      IDOK, 129, 119, 55, 14);
    addCurveControl(dialog, L"BUTTON", L"Cancel", WS_TABSTOP | BS_PUSHBUTTON,
      IDCANCEL, 189, 119, 55, 14);
    SendMessageW(dialog, DM_SETDEFID, IDOK, 0);
    SetFocus(start);
    SendMessageW(start, EM_SETSEL, 0, -1);
    return FALSE;
  }
  if (message == WM_COMMAND) {
    auto* state = reinterpret_cast<CurveDialogState*>(GetWindowLongPtrW(dialog, DWLP_USER));
    switch (LOWORD(wParam)) {
      case BeatMode:
      case TimeMode:
        rememberDuration(dialog, *state);
        updateDurationMode(dialog, *state, LOWORD(wParam) == TimeMode);
        return TRUE;
      case IDOK: {
        const auto readVelocity = [dialog](int id) {
          HWND edit = GetDlgItem(dialog, id);
          const int length = GetWindowTextLengthW(edit);
          if (length < 1 || length > 3) return 0;
          wchar_t text[4]{};
          GetWindowTextW(edit, text, 4);
          int value = 0;
          for (int index = 0; index < length; ++index) {
            if (text[index] < L'0' || text[index] > L'9') return 0;
            value = value * 10 + text[index] - L'0';
          }
          return value <= 127 ? value : 0;
        };
        const int start = readVelocity(StartVelocity);
        const int final = readVelocity(FinalVelocity);
        if (!start || !final) {
          MessageBeep(MB_OK);
          HWND invalid = GetDlgItem(dialog, !start ? StartVelocity : FinalVelocity);
          SetFocus(invalid);
          SendMessageW(invalid, EM_SETSEL, 0, -1);
          return TRUE;
        }
        const auto shape = SendDlgItemMessageW(dialog, CurveShape, CB_GETCURSEL, 0, 0);
        rememberDuration(dialog, *state);
        const auto encode = [](const wchar_t* value) {
          char utf8[192]{};
          WideCharToMultiByte(CP_UTF8, 0, value, -1, utf8, sizeof(utf8), nullptr, nullptr);
          std::string text(utf8);
          std::replace(text.begin(), text.end(), ',', ' ');
          return text;
        };
        state->result = std::to_string(start) + "," + std::to_string(final) + ","
          + std::to_string(shape) + "," + (state->timeMode ? "time," : "beats,")
          + encode(state->beats.data()) + "," + encode(state->seconds.data());
        EndDialog(dialog, IDOK);
        return TRUE;
      }
      case IDCANCEL:
        EndDialog(dialog, IDCANCEL);
        return TRUE;
    }
  }
  return FALSE;
}

const char* showCrescendoDialogWithValues(const char* saved) {
  struct DialogTemplate {
    DLGTEMPLATE dialog;
    WORD menu, windowClass, title, pointSize;
    wchar_t font[13];
  };
  alignas(DWORD) DialogTemplate layout{};
  layout.dialog.style = WS_POPUP | WS_CAPTION | WS_SYSMENU | DS_MODALFRAME | DS_CENTER | DS_SETFONT;
  layout.dialog.cx = 252;
  layout.dialog.cy = 142;
  layout.pointSize = 9;
  wcscpy_s(layout.font, L"Segoe UI");
  CurveDialogState state;
  if (saved) {
    std::array<std::string, 6> values;
    std::string input(saved, strnlen_s(saved, 512));
    size_t first = 0;
    for (auto& value : values) {
      const auto last = input.find(',', first);
      value = input.substr(first, last == std::string::npos ? last : last - first);
      if (last == std::string::npos) break;
      first = last + 1;
    }
    if (!values[0].empty()) state.start.assign(values[0].begin(), values[0].end());
    state.final.assign(values[1].begin(), values[1].end());
    std::from_chars(values[2].data(), values[2].data() + values[2].size(), state.shape);
    state.shape = std::clamp(state.shape, 0, 5);
    state.timeMode = values[3] == "time";
    MultiByteToWideChar(CP_UTF8, 0, values[4].c_str(), -1, state.beats.data(), static_cast<int>(state.beats.size()));
    MultiByteToWideChar(CP_UTF8, 0, values[5].c_str(), -1, state.seconds.data(), static_cast<int>(state.seconds.size()));
  }
  static std::string response;
  const auto result = DialogBoxIndirectParamW(GetModuleHandleW(nullptr), &layout.dialog,
    GetActiveWindow(), curveDialog, reinterpret_cast<LPARAM>(&state));
  response = result == IDOK ? std::move(state.result) : "";
  return response.c_str();
}

const char* showCrescendoDialog() { return showCrescendoDialogWithValues(nullptr); }

void* crescendoDialogArgs(void**, int) {
  return const_cast<char*>(showCrescendoDialog());
}

void* crescendoValuesArgs(void** args, int count) {
  return count == 1 ? const_cast<char*>(showCrescendoDialogWithValues(static_cast<const char*>(args[0]))) : nullptr;
}

std::wstring menuText(const char* utf8, int length) {
  const int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, length, nullptr, 0);
  if (size <= 0) return {};
  std::wstring title(size, L'\0');
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, length, title.data(), size);
  return title;
}

struct TitledMenu {
  struct Option { std::wstring label; bool checked; };
  std::wstring title;
  std::vector<Option> options;
  HWND list = nullptr;
};

constexpr int menuListId = 201;

void selectMenuItem(HWND dialog, HWND list, int index) {
  if (list && index >= 0) EndDialog(dialog, index + 1);
}

INT_PTR CALLBACK titledMenuDialog(HWND dialog, UINT message, WPARAM wParam, LPARAM param) {
  if (message == WM_INITDIALOG) {
    auto& menu = *reinterpret_cast<TitledMenu*>(param);
    SetWindowLongPtrW(dialog, DWLP_USER, param);
    SetWindowTextW(dialog, menu.title.c_str());
    RECT area{};
    GetClientRect(dialog, &area);
    constexpr int padding = 6;
    menu.list = CreateWindowExW(WS_EX_CLIENTEDGE, WC_LISTVIEWW, L"",
      WS_CHILD | WS_VISIBLE | WS_TABSTOP | LVS_REPORT | LVS_SINGLESEL | LVS_NOCOLUMNHEADER
        | LVS_SHOWSELALWAYS,
      padding, padding, area.right - 2 * padding, area.bottom - 2 * padding,
      dialog, reinterpret_cast<HMENU>(static_cast<INT_PTR>(menuListId)),
      GetModuleHandleW(nullptr), nullptr);
    if (!menu.list) { EndDialog(dialog, 0); return TRUE; }
    SendMessageW(menu.list, WM_SETFONT, SendMessageW(dialog, WM_GETFONT, 0, 0), TRUE);
    ListView_SetExtendedListViewStyle(menu.list, LVS_EX_CHECKBOXES | LVS_EX_FULLROWSELECT);
    LVCOLUMNW column{};
    column.mask = LVCF_WIDTH;
    RECT listArea{};
    GetClientRect(menu.list, &listArea);
    column.cx = listArea.right - GetSystemMetrics(SM_CXVSCROLL);
    SendMessageW(menu.list, LVM_INSERTCOLUMNW, 0, reinterpret_cast<LPARAM>(&column));

    int selected = -1;
    for (size_t index = 0; index < menu.options.size(); ++index) {
      auto& option = menu.options[index];
      LVITEMW entry{};
      entry.mask = LVIF_TEXT;
      entry.iItem = static_cast<int>(index);
      entry.pszText = option.label.data();
      SendMessageW(menu.list, LVM_INSERTITEMW, 0, reinterpret_cast<LPARAM>(&entry));
      ListView_SetCheckState(menu.list, entry.iItem, option.checked);
      if (option.checked && selected < 0) selected = entry.iItem;
    }
    selected = std::max(0, selected);
    ListView_SetItemState(menu.list, selected, LVIS_SELECTED | LVIS_FOCUSED, LVIS_SELECTED | LVIS_FOCUSED);
    ListView_EnsureVisible(menu.list, selected, FALSE);
    SetFocus(menu.list);
    return FALSE;
  }
  auto* menu = reinterpret_cast<TitledMenu*>(GetWindowLongPtrW(dialog, DWLP_USER));
  if (message == WM_COMMAND && LOWORD(wParam) == IDCANCEL) {
    EndDialog(dialog, 0);
    return TRUE;
  }
  if (!menu || !menu->list) return FALSE;
  if (message == WM_COMMAND && LOWORD(wParam) == IDOK) {
    selectMenuItem(dialog, menu->list, ListView_GetNextItem(menu->list, -1, LVNI_SELECTED));
    return TRUE;
  }
  if (message == WM_NOTIFY && reinterpret_cast<NMHDR*>(param)->hwndFrom == menu->list) {
    const auto code = reinterpret_cast<NMHDR*>(param)->code;
    if (code == NM_CLICK) {
      selectMenuItem(dialog, menu->list, reinterpret_cast<NMITEMACTIVATE*>(param)->iItem);
    } else if (code == NM_RETURN) {
      selectMenuItem(dialog, menu->list, ListView_GetNextItem(menu->list, -1, LVNI_SELECTED));
    } else if (code == LVN_KEYDOWN && reinterpret_cast<NMLVKEYDOWN*>(param)->wVKey == VK_SPACE) {
      selectMenuItem(dialog, menu->list, ListView_GetNextItem(menu->list, -1, LVNI_SELECTED));
    }
  }
  return FALSE;
}

int showTitledMenu(const char* title, const char* options) {
  if (!title || !options || !*options) return 0;
  TitledMenu menu;
  menu.title = menuText(title, static_cast<int>(std::strlen(title)));
  if (menu.title.empty()) return 0;
  for (const char* first = options; *first;) {
    const char* last = std::strchr(first, '|');
    const bool checked = *first == '!';
    const char* label = first + checked;
    const int length = static_cast<int>(last ? last - label : std::strlen(label));
    menu.options.push_back({menuText(label, length), checked});
    if (!last) break;
    first = last + 1;
  }

  INITCOMMONCONTROLSEX controls{sizeof(controls), ICC_LISTVIEW_CLASSES};
  if (!InitCommonControlsEx(&controls)) return 0;
  struct MenuTemplate {
    DLGTEMPLATE dialog;
    WORD menu, windowClass, title, pointSize;
    wchar_t font[13];
  };
  alignas(DWORD) MenuTemplate layout{};
  layout.dialog.style = WS_POPUP | WS_CAPTION | WS_SYSMENU | DS_MODALFRAME | DS_CENTER | DS_SETFONT;
  layout.dialog.cx = 200;
  layout.dialog.cy = static_cast<short>(menu.options.size() * 11 + 12);
  layout.pointSize = 9;
  wcscpy_s(layout.font, L"Segoe UI");
  const auto selection = DialogBoxIndirectParamW(GetModuleHandleW(nullptr), &layout.dialog,
    GetActiveWindow(), titledMenuDialog, reinterpret_cast<LPARAM>(&menu));
  return selection > 0 ? static_cast<int>(selection) : 0;
}

void* titledMenuArgs(void** args, int count) {
  const int selected = count == 2
    ? showTitledMenu(static_cast<const char*>(args[0]), static_cast<const char*>(args[1])) : 0;
  return reinterpret_cast<void*>(static_cast<INT_PTR>(selected));
}

bool playMIDI(ReaProject* project, MediaTrack* track, const char* encoded, bool phrase) {
  if (!project || enumProjects(-1, nullptr, 0) != project || !track
      || !validPointer(project, track, "MediaTrack*") || !encoded) return false;
  const size_t stride = phrase ? 22 : 6;
  const auto size = strnlen_s(encoded, 12289);
  if (size == 0 || size > 12288 || size % stride != 0) return false;
  std::vector<TimedNote> notes;
  for (size_t offset = 0; offset < size; offset += stride) {
    Note note{};
    for (size_t index = 0; index < 3; ++index) {
      unsigned value = 0;
      const char* first = encoded + offset + index * 2;
      const auto result = std::from_chars(first, first + 2, value, 16);
      if (result.ec != std::errc{} || result.ptr != first + 2 || value > 127) return false;
      note[index] = static_cast<unsigned char>(value);
    }
    if (note[0] > 15 || note[2] == 0) return false;
    double on = midiOnset, off = midiRelease;
    if (phrase) {
      const char* start = encoded + offset + 6;
      unsigned begin = 0, end = 0;
      const auto a = std::from_chars(start, start + 8, begin, 16);
      const auto b = std::from_chars(start + 8, start + 16, end, 16);
      if (a.ptr != start + 8 || b.ptr != start + 16 || a.ec != std::errc{}
          || b.ec != std::errc{} || begin >= end || end > 120000) return false;
      on = midiOnset + begin / 1000.0;
      off = midiOnset + end / 1000.0;
    }
    notes.push_back({note, on, off});
  }
  return output(project, track, -1, std::make_unique<OneShot>(notes), 1.0, phrase);
}

bool playNotes(ReaProject* project, MediaTrack* track, const char* encoded) {
  return playMIDI(project, track, encoded, false);
}

bool playPhrase(ReaProject* project, MediaTrack* track, const char* encoded) {
  return playMIDI(project, track, encoded, true);
}

void* phraseArgs(void** args, int count) {
  const bool ok = count == 3 && playPhrase(static_cast<ReaProject*>(args[0]),
    static_cast<MediaTrack*>(args[1]), static_cast<const char*>(args[2]));
  return reinterpret_cast<void*>(static_cast<INT_PTR>(ok));
}

void* projectClickArgs(void** args, int count) {
  const bool ok = count == 5 && args[4] && playProjectClick(static_cast<ReaProject*>(args[0]),
    static_cast<int>(reinterpret_cast<INT_PTR>(args[1])), static_cast<const char*>(args[2]),
    static_cast<const char*>(args[3]), *static_cast<double*>(args[4]));
  return reinterpret_cast<void*>(static_cast<INT_PTR>(ok));
}

void* noteArgs(void** args, int count) {
  const bool ok = count == 3 && playNotes(static_cast<ReaProject*>(args[0]),
    static_cast<MediaTrack*>(args[1]), static_cast<const char*>(args[2]));
  return reinterpret_cast<void*>(static_cast<INT_PTR>(ok));
}

void* settingsRevisionArgs(void**, int) {
  return reinterpret_cast<void*>(static_cast<INT_PTR>(metronomeRevision));
}
const char settingsRevisionDef[] = "int\0\0\0Revision of the project metronome settings dialog and speed actions.";
const char projectClickDef[] = "bool\0ReaProject*,int,const char*,const char*,double\0"
  "project,voice,settings,sample,multiplier\0Preview the native project metronome click.";
const char notesDef[] = "bool\0ReaProject*,MediaTrack*,const char*\0project,track,notes\0"
  "Preview MIDI notes through the track. Pass hex triples of channel, pitch, and velocity.";


const char crescendoDialogDef[] = "const char*\0\0\0Show the accessible velocity crescendo dialog.";

const char titledMenuDef[] = "int\0const char*,const char*\0title,options\0"
  "Show a titled keyboard menu. Separate options with | and prefix checked options with !.";

const char crescendoValuesDef[] = "const char*\0const char*\0values\0"
  "Show the crescendo dialog with start,final,shape,unit,beats,seconds defaults.";

const char phraseDef[] = "bool\0ReaProject*,MediaTrack*,const char*\0project,track,notes\0"
  "Preview a timed MIDI phrase. Pass channel, pitch, velocity, start and end milliseconds as hex.";

void registerFunctions(bool add) {
  registerAPI(add ? "API_VMKStep_PlayPhrase" : "-API_VMKStep_PlayPhrase", reinterpret_cast<void*>(playPhrase));
  registerAPI(add ? "APIdef_VMKStep_PlayPhrase" : "-APIdef_VMKStep_PlayPhrase", const_cast<char*>(phraseDef));
  registerAPI(add ? "APIvararg_VMKStep_PlayPhrase" : "-APIvararg_VMKStep_PlayPhrase", reinterpret_cast<void*>(phraseArgs));
  registerAPI(add ? "API_VMKStep_CrescendoDialogWithValues" : "-API_VMKStep_CrescendoDialogWithValues", reinterpret_cast<void*>(showCrescendoDialogWithValues));
  registerAPI(add ? "APIdef_VMKStep_CrescendoDialogWithValues" : "-APIdef_VMKStep_CrescendoDialogWithValues", const_cast<char*>(crescendoValuesDef));
  registerAPI(add ? "APIvararg_VMKStep_CrescendoDialogWithValues" : "-APIvararg_VMKStep_CrescendoDialogWithValues", reinterpret_cast<void*>(crescendoValuesArgs));
  registerAPI(add ? "API_VMKStep_TitledMenu" : "-API_VMKStep_TitledMenu", reinterpret_cast<void*>(showTitledMenu));
  registerAPI(add ? "APIdef_VMKStep_TitledMenu" : "-APIdef_VMKStep_TitledMenu", const_cast<char*>(titledMenuDef));
  registerAPI(add ? "APIvararg_VMKStep_TitledMenu" : "-APIvararg_VMKStep_TitledMenu", reinterpret_cast<void*>(titledMenuArgs));
  registerAPI(add ? "API_VMKStep_CrescendoDialog" : "-API_VMKStep_CrescendoDialog", reinterpret_cast<void*>(showCrescendoDialog));
  registerAPI(add ? "APIdef_VMKStep_CrescendoDialog" : "-APIdef_VMKStep_CrescendoDialog", const_cast<char*>(crescendoDialogDef));
  registerAPI(add ? "APIvararg_VMKStep_CrescendoDialog" : "-APIvararg_VMKStep_CrescendoDialog", reinterpret_cast<void*>(crescendoDialogArgs));
  registerAPI(add ? "API_VMKStep_PlayProjectClick" : "-API_VMKStep_PlayProjectClick", reinterpret_cast<void*>(playProjectClick));
  registerAPI(add ? "APIdef_VMKStep_PlayProjectClick" : "-APIdef_VMKStep_PlayProjectClick", const_cast<char*>(projectClickDef));
  registerAPI(add ? "APIvararg_VMKStep_PlayProjectClick" : "-APIvararg_VMKStep_PlayProjectClick", reinterpret_cast<void*>(projectClickArgs));
  registerAPI(add ? "API_VMKStep_PlayNotes" : "-API_VMKStep_PlayNotes", reinterpret_cast<void*>(playNotes));
  registerAPI(add ? "APIdef_VMKStep_PlayNotes" : "-APIdef_VMKStep_PlayNotes", const_cast<char*>(notesDef));
  registerAPI(add ? "APIvararg_VMKStep_PlayNotes" : "-APIvararg_VMKStep_PlayNotes", reinterpret_cast<void*>(noteArgs));
  registerAPI(add ? "API_VMKStep_SettingsRevision" : "-API_VMKStep_SettingsRevision", reinterpret_cast<void*>(settingsRevision));
  registerAPI(add ? "APIdef_VMKStep_SettingsRevision" : "-APIdef_VMKStep_SettingsRevision", const_cast<char*>(settingsRevisionDef));
  registerAPI(add ? "APIvararg_VMKStep_SettingsRevision" : "-APIvararg_VMKStep_SettingsRevision", reinterpret_cast<void*>(settingsRevisionArgs));
  registerAPI(add ? "hookcommand2" : "-hookcommand2", reinterpret_cast<void*>(metronomeAction));
  registerAPI(add ? "timer" : "-timer", reinterpret_cast<void*>(timer));
}
}

extern "C" REAPER_PLUGIN_DLL_EXPORT int REAPER_PLUGIN_ENTRYPOINT(REAPER_PLUGIN_HINSTANCE,
    reaper_plugin_info_t* info) {
  if (!info) {
    if (registerAPI) {
      registerFunctions(false);
      previews.clear();
      registerAPI = nullptr;
    }
    return 0;
  }
  if (info->caller_version != REAPER_PLUGIN_VERSION || !info->GetFunc || !info->Register) return 0;
  auto bind = [info](auto& function, const char* name) {
    function = reinterpret_cast<std::remove_reference_t<decltype(function)>>(info->GetFunc(name));
    return function != nullptr;
  };
  if (!bind(createSource, "PCM_Source_CreateFromType") || !bind(openSource, "PCM_Source_CreateFromFile")
      || !bind(globalConfig, "get_config_var") || !bind(enumProjects, "EnumProjects")
      || !bind(validPointer, "ValidatePtr2") || !bind(playPreview, "PlayPreview")
      || !bind(stopPreview, "StopPreview") || !bind(playTrack, "PlayTrackPreview2")
      || !bind(stopTrack, "StopTrackPreview2")) return 0;
  registerAPI = info->Register;
  registerFunctions(true);
  return 1;
}
