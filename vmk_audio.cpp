#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include "reaper_plugin.h"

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

class OneShot final : public PCM_source {
public:
  OneShot(std::unique_ptr<PCM_source> source, double length)
    : source_(std::move(source)), length_(length) {}
  explicit OneShot(std::vector<Note> notes) : notes_(std::move(notes)), length_(0.22) {}
  PCM_source* Duplicate() override {
    if (source_) return new OneShot(std::unique_ptr<PCM_source>(source_->Duplicate()), length_);
    return new OneShot(notes_);
  }
  bool IsAvailable() override { return source_ ? source_->IsAvailable() : !notes_.empty(); }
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
    sendAt(block, midiOnset, true);
    sendAt(block, midiRelease, false);
  }

private:
  void sendAt(PCM_source_transfer_t* block, double time, bool on) const {
    const auto offset = static_cast<int>(std::llround((time - block->time_s) * block->samplerate));
    if (offset < 0 || offset >= block->length) return;
    for (const auto& note : notes_) {
      MIDI_event_t event{};
      event.frame_offset = offset;
      event.size = 3;
      event.midi_message[0] = static_cast<unsigned char>((on ? 0x90 : 0x80) | note[0]);
      event.midi_message[1] = note[1];
      event.midi_message[2] = on ? note[2] : 0;
      block->midi_events->AddItem(&event);
    }
  }
  std::unique_ptr<PCM_source> source_;
  std::vector<Note> notes_;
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
            double volume) {
  collectPreviews();
  auto preview = std::make_unique<Preview>(project, track, channel, std::move(sound), volume);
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

bool playNotes(ReaProject* project, MediaTrack* track, const char* encoded) {
  if (!project || enumProjects(-1, nullptr, 0) != project || !track
      || !validPointer(project, track, "MediaTrack*") || !encoded) return false;
  const auto size = strnlen_s(encoded, 12289);
  if (size == 0 || size > 12288 || size % 6 != 0) return false;
  std::vector<Note> notes;
  for (size_t offset = 0; offset < size; offset += 6) {
    Note note{};
    for (size_t index = 0; index < 3; ++index) {
      unsigned value = 0;
      const char* first = encoded + offset + index * 2;
      const auto result = std::from_chars(first, first + 2, value, 16);
      if (result.ec != std::errc{} || result.ptr != first + 2 || value > 127) return false;
      note[index] = static_cast<unsigned char>(value);
    }
    if (note[0] > 15 || note[2] == 0) return false;
    notes.push_back(note);
  }
  return output(project, track, -1, std::make_unique<OneShot>(std::move(notes)), 1.0);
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


void registerFunctions(bool add) {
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
