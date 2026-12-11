#include "native_analysis.h"

#include <sapi.h>
#include <shcore.h>

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <winrt/Windows.AI.MachineLearning.h>
#include <winrt/Windows.Data.Pdf.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Globalization.h>
#include <winrt/Windows.Graphics.Imaging.h>
#include <winrt/Windows.Media.Editing.h>
#include <winrt/Windows.Media.FaceAnalysis.h>
#include <winrt/Windows.Media.MediaProperties.h>
#include <winrt/Windows.Media.Ocr.h>
#include <winrt/Windows.Media.Transcoding.h>
#include <winrt/Windows.Storage.Streams.h>
#include <winrt/Windows.Storage.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <condition_variable>
#include <chrono>
#include <cmath>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

namespace native_analysis {
namespace {

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;
using Result = flutter::MethodResult<EncodableValue>;

namespace wai = winrt::Windows::AI::MachineLearning;
namespace wgi = winrt::Windows::Graphics::Imaging;
namespace wst = winrt::Windows::Storage;
namespace wss = winrt::Windows::Storage::Streams;

constexpr UINT kReplyMessage = WM_APP + 0x51;

HWND g_window = nullptr;
std::mutex g_reply_mutex;
std::deque<std::function<void()>> g_replies;
std::unique_ptr<flutter::MethodChannel<EncodableValue>> g_ocr_channel;
std::unique_ptr<flutter::MethodChannel<EncodableValue>> g_video_channel;
std::unique_ptr<flutter::MethodChannel<EncodableValue>> g_window_channel;
std::atomic<bool> g_video_cancelled{false};

// ------------------------------------------------------------------ threading

// Flutter replies must be sent on the platform thread: queue them and wake the window.
void Reply(std::function<void()> fn) {
  {
    std::lock_guard<std::mutex> lock(g_reply_mutex);
    g_replies.push_back(std::move(fn));
  }
  PostMessage(g_window, kReplyMessage, 0, 0);
}

// Each request runs on its own worker thread in the multi-threaded apartment, where
// blocking on WinRT async calls (.get()) is allowed.
void RunInBackground(std::function<void()> work) {
  std::thread([work = std::move(work)]() {
    // Below normal: the PC stays responsive while files are read.
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL);
    winrt::init_apartment(winrt::apartment_type::multi_threaded);
    try {
      work();
    } catch (...) {
    }
    winrt::uninit_apartment();
  }).detach();
}

// ------------------------------------------------------------------ power

// Battery saver, or on battery at this charge or below: low power.
constexpr int kLowBatteryPercent = 20;

struct PowerState {
  bool on_battery = false;
  int percent = -1;  // -1: unknown / no battery
  bool saver = false;
};

PowerState ReadPower() {
  PowerState p;
  SYSTEM_POWER_STATUS s{};
  if (!GetSystemPowerStatus(&s)) return p;
  p.on_battery = s.ACLineStatus == 0;
  p.percent = s.BatteryLifePercent == 255 ? -1 : static_cast<int>(s.BatteryLifePercent);
  p.saver = (s.SystemStatusFlag & 1) != 0;  // battery saver on
  return p;
}

bool IsLowPower(const PowerState& p) {
  return p.saver || (p.on_battery && p.percent >= 0 && p.percent <= kLowBatteryPercent);
}

// Low power: this thread at the lowest priority and in Windows' power-saving mode
// (EcoQoS – efficiency cores, lower clock), so a PC on battery saver or busy with
// another app keeps its CPU for the window and that app. Otherwise normal again.
void UseLowPower(bool low) {
  THREAD_POWER_THROTTLING_STATE state{};
  state.Version = THREAD_POWER_THROTTLING_CURRENT_VERSION;
  state.ControlMask = THREAD_POWER_THROTTLING_EXECUTION_SPEED;
  state.StateMask = low ? THREAD_POWER_THROTTLING_EXECUTION_SPEED : 0;
  SetThreadInformation(GetCurrentThread(), ThreadPowerThrottling, &state, sizeof(state));
  SetThreadPriority(GetCurrentThread(), low ? THREAD_PRIORITY_LOWEST : THREAD_PRIORITY_NORMAL);
}

// Images: a few long-lived workers, so each keeps its OCR engine (created once per
// thread) instead of building one per picture. Sized to the CPU, like the Dart side.
class ImagePool {
 public:
  // Room for the extra picture lanes Dart opens once PDFs are done (boostedPictureLanes
  // in indexer.dart: two more, leaving two cores free). Until then Dart sends only
  // Size() at a time, so the extra threads wait.
  static ImagePool& Instance() {
    static ImagePool* pool = new ImagePool(BoostedSize());  // never destroyed: threads run until exit
    return *pool;
  }

  // Pages of scanned PDFs: a pool of their own. One PDF's pages are read side by side
  // here, not one after another on the single image thread that took the PDF – a
  // 200-page scan kept one thread busy for minutes while the others sat idle. Its own
  // threads, as the image thread that took the PDF waits for its pages.
  static ImagePool& Pages() {
    static ImagePool* pool = new ImagePool(Size());
    return *pool;
  }

  static unsigned Size() { return (std::max)(2u, (std::min)(4u, std::thread::hardware_concurrency() / 2)); }

  static unsigned BoostedSize() {
    const unsigned cores = std::thread::hardware_concurrency();
    const unsigned free_cap = cores > 2 ? cores - 2 : 1;
    return (std::max)(Size(), (std::min)(Size() + 2, free_cap));
  }

  void Post(std::function<void()> work) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      jobs_.push_back(std::move(work));
    }
    ready_.notify_one();
  }

 private:
  explicit ImagePool(unsigned n) {
    for (unsigned i = 0; i < n; i++) std::thread([this]() { Loop(); }).detach();
  }

  void Loop() {
    // Normal priority, like the Dart readers next to them: below normal, pictures got
    // only the CPU the PDF and document readers left over. Videos run lowest (see
    // HandleVideo); two cores always stay free (pool and lane sizes).
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_NORMAL);
    winrt::init_apartment(winrt::apartment_type::multi_threaded);
    bool low = false;
    for (;;) {
      std::function<void()> work;
      {
        std::unique_lock<std::mutex> lock(mutex_);
        ready_.wait(lock, [this]() { return !jobs_.empty(); });
        work = std::move(jobs_.front());
        jobs_.pop_front();
      }
      // Checked before every picture (microseconds): plugging in or out takes effect at once.
      const bool now_low = IsLowPower(ReadPower());
      if (now_low != low) {
        low = now_low;
        UseLowPower(low);
      }
      try {
        work();
      } catch (...) {
      }
    }
  }

  std::mutex mutex_;
  std::condition_variable ready_;
  std::deque<std::function<void()>> jobs_;
};

std::shared_ptr<Result> Share(std::unique_ptr<Result> r) {
  return std::shared_ptr<Result>(std::move(r));
}

const std::string* StringArg(const flutter::MethodCall<EncodableValue>& call, const char* key) {
  const auto* args = std::get_if<EncodableMap>(call.arguments());
  if (!args) return nullptr;
  auto it = args->find(EncodableValue(std::string(key)));
  if (it == args->end()) return nullptr;
  return std::get_if<std::string>(&it->second);
}

// 0-based page numbers ("pages": [3, 7]); empty when absent.
std::vector<uint32_t> PagesArg(const flutter::MethodCall<EncodableValue>& call) {
  std::vector<uint32_t> out;
  const auto* args = std::get_if<EncodableMap>(call.arguments());
  if (!args) return out;
  auto it = args->find(EncodableValue(std::string("pages")));
  if (it == args->end()) return out;
  const auto* list = std::get_if<EncodableList>(&it->second);
  if (!list) return out;
  for (const auto& v : *list) {
    if (const auto* i = std::get_if<int32_t>(&v)) {
      if (*i >= 0) out.push_back(static_cast<uint32_t>(*i));
    } else if (const auto* l = std::get_if<int64_t>(&v)) {
      if (*l >= 0) out.push_back(static_cast<uint32_t>(*l));
    }
  }
  return out;
}

double DoubleArg(const flutter::MethodCall<EncodableValue>& call, const char* key, double fallback) {
  const auto* args = std::get_if<EncodableMap>(call.arguments());
  if (!args) return fallback;
  auto it = args->find(EncodableValue(std::string(key)));
  if (it == args->end()) return fallback;
  if (const auto* d = std::get_if<double>(&it->second)) return *d;
  if (const auto* i = std::get_if<int32_t>(&it->second)) return static_cast<double>(*i);
  return fallback;
}

// ------------------------------------------------------------------ images

// Decodes |stream|, upright (EXIF orientation applied), long side at most |max_side|.
// With |min_side|, smaller pictures are enlarged (up to 2.5x) towards it: Windows OCR
// misses text only a few pixels tall – screenshots, scaled-down photos, video frames –
// which it reads reliably once enlarged.
// |decoder| can give several bitmaps (one for OCR, one for the classifier): the file is
// opened and its header parsed once.
wgi::SoftwareBitmap Decode(const wgi::BitmapDecoder& decoder, uint32_t max_side, uint32_t min_side = 0) {
  wgi::BitmapTransform transform;
  // Scaling happens before rotation, so it uses the stored (unrotated) size.
  const uint32_t w = decoder.PixelWidth();
  const uint32_t h = decoder.PixelHeight();
  const uint32_t long_side = (std::max)(w, h);
  double s = 1.0;
  if (max_side > 0 && long_side > max_side) {
    s = static_cast<double>(max_side) / static_cast<double>(long_side);
  } else if (min_side > 0 && long_side > 0 && long_side < min_side) {
    s = (std::min)(2.5, static_cast<double>(min_side) / static_cast<double>(long_side));
  }
  if (s != 1.0) {
    transform.ScaledWidth((std::max)(1u, static_cast<uint32_t>(std::lround(w * s))));
    transform.ScaledHeight((std::max)(1u, static_cast<uint32_t>(std::lround(h * s))));
    transform.InterpolationMode(s < 1 ? wgi::BitmapInterpolationMode::Fant : wgi::BitmapInterpolationMode::Cubic);
  }
  return decoder
      .GetSoftwareBitmapAsync(wgi::BitmapPixelFormat::Bgra8, wgi::BitmapAlphaMode::Premultiplied,
                              transform, wgi::ExifOrientationMode::RespectExifOrientation,
                              wgi::ColorManagementMode::DoNotColorManage)
      .get();
}

wgi::SoftwareBitmap Decode(const wss::IRandomAccessStream& stream, uint32_t max_side, uint32_t min_side = 0) {
  return Decode(wgi::BitmapDecoder::CreateAsync(stream).get(), max_side, min_side);
}

// Opened straight from the path (Win32 underneath). StorageFile goes through the
// Storage broker – several async hops per file, paid again for each of thousands of
// pictures. It stays as the fallback.
wss::IRandomAccessStream OpenFile(const std::string& path) {
  const std::wstring wide(winrt::to_hstring(path));
  wss::IRandomAccessStream stream{nullptr};
  if (SUCCEEDED(CreateRandomAccessStreamOnFile(
          wide.c_str(), static_cast<DWORD>(wst::FileAccessMode::Read),
          reinterpret_cast<const GUID&>(winrt::guid_of<wss::IRandomAccessStream>()), winrt::put_abi(stream))) &&
      stream) {
    return stream;
  }
  auto file = wst::StorageFile::GetFileFromPathAsync(winrt::to_hstring(path)).get();
  return file.OpenAsync(wst::FileAccessMode::Read).get();
}

// Milliseconds since |since|, for the per-step timings sent back with each picture.
int64_t MsSince(std::chrono::steady_clock::time_point since) {
  return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - since).count();
}

// ------------------------------------------------------------------ OCR

using winrt::Windows::Media::Ocr::OcrEngine;

// The user's display languages first. If none of them has Windows OCR installed (an
// Indian or other regional profile often hasn't), any installed OCR language –
// English preferred – instead of no text reading at all.
OcrEngine CreateOcrEngine() {
  try {
    if (auto e = OcrEngine::TryCreateFromUserProfileLanguages()) return e;
  } catch (...) {
  }
  try {
    const auto langs = OcrEngine::AvailableRecognizerLanguages();
    for (const auto& l : langs) {
      const std::wstring tag = l.LanguageTag().c_str();
      if (tag.rfind(L"en", 0) == 0) {
        if (auto e = OcrEngine::TryCreateFromLanguage(l)) return e;
      }
    }
    for (const auto& l : langs) {
      if (auto e = OcrEngine::TryCreateFromLanguage(l)) return e;
    }
  } catch (...) {
  }
  return nullptr;
}

OcrEngine OcrEngineForThread() {
  thread_local OcrEngine engine{nullptr};
  thread_local bool tried = false;
  if (!tried) {
    tried = true;
    engine = CreateOcrEngine();
  }
  return engine;
}

// ------------------------------------------------------------------ Hindi / Tamil (Tesseract)
//
// Windows OCR has no Hindi or Tamil. Tesseract (installed by the user) reads them with the
// models bundled in the app; Dart says where both are, and until then nothing runs. Only
// lines with a confidently read Devanagari or Tamil word are kept: Windows OCR already has
// the English, and Tesseract turns plain photos and Latin text into low-confidence noise.

struct IndicConfig {
  std::wstring bin;
  std::wstring tessdata;
  std::wstring languages;
};

std::mutex g_indic_mutex;
std::shared_ptr<const IndicConfig> g_indic;
std::atomic<uint32_t> g_indic_counter{0};

std::shared_ptr<const IndicConfig> IndicConfigNow() {
  std::lock_guard<std::mutex> lock(g_indic_mutex);
  return g_indic;
}

bool IndicReady() { return IndicConfigNow() != nullptr; }

void ConfigureIndic(const std::string& bin, const std::string& tessdata, const std::string& languages) {
  // One thread per Tesseract run: several pictures are read at once.
  SetEnvironmentVariableW(L"OMP_THREAD_LIMIT", L"1");
  auto c = std::make_shared<IndicConfig>();
  c->bin = std::wstring(winrt::to_hstring(bin));
  c->tessdata = std::wstring(winrt::to_hstring(tessdata));
  c->languages = std::wstring(winrt::to_hstring(languages));
  std::lock_guard<std::mutex> lock(g_indic_mutex);
  g_indic = c;
}

bool WritePng(const wgi::SoftwareBitmap& bitmap, const std::wstring& path) {
  const auto opaque =
      wgi::SoftwareBitmap::Convert(bitmap, wgi::BitmapPixelFormat::Bgra8, wgi::BitmapAlphaMode::Ignore);
  wss::InMemoryRandomAccessStream stream;
  auto encoder = wgi::BitmapEncoder::CreateAsync(wgi::BitmapEncoder::PngEncoderId(), stream).get();
  encoder.SetSoftwareBitmap(opaque);
  encoder.FlushAsync().get();
  const auto size = static_cast<uint32_t>(stream.Size());
  wss::Buffer buffer(size);
  stream.Seek(0);
  stream.ReadAsync(buffer, size, wss::InputStreamOptions::None).get();
  HANDLE f = CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_TEMPORARY, nullptr);
  if (f == INVALID_HANDLE_VALUE) return false;
  DWORD written = 0;
  const bool ok = WriteFile(f, buffer.data(), buffer.Length(), &written, nullptr) && written == buffer.Length();
  CloseHandle(f);
  return ok;
}

// Runs |command| without a window and returns what it printed, or "" if it failed.
// A run that takes longer than 20 s is stopped.
std::string RunCapture(std::wstring command) {
  SECURITY_ATTRIBUTES sa{sizeof(sa), nullptr, TRUE};
  HANDLE read = nullptr, write = nullptr;
  if (!CreatePipe(&read, &write, &sa, 0)) return "";
  SetHandleInformation(read, HANDLE_FLAG_INHERIT, 0);
  HANDLE nul = CreateFileW(L"NUL", GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa,
                           OPEN_EXISTING, 0, nullptr);
  STARTUPINFOW si{};
  si.cb = sizeof(si);
  si.dwFlags = STARTF_USESTDHANDLES;
  si.hStdInput = nul;
  si.hStdOutput = write;
  si.hStdError = nul;
  PROCESS_INFORMATION pi{};
  const BOOL started = CreateProcessW(nullptr, command.data(), nullptr, nullptr, TRUE, CREATE_NO_WINDOW, nullptr,
                                      nullptr, &si, &pi);
  CloseHandle(write);
  if (nul != INVALID_HANDLE_VALUE) CloseHandle(nul);
  if (!started) {
    CloseHandle(read);
    return "";
  }
  HANDLE process = pi.hProcess;
  std::thread watchdog([process]() {
    if (WaitForSingleObject(process, 20000) == WAIT_TIMEOUT) TerminateProcess(process, 1);
  });
  std::string out;
  char chunk[4096];
  DWORD n = 0;
  while (ReadFile(read, chunk, sizeof(chunk), &n, nullptr) && n > 0) out.append(chunk, n);
  watchdog.join();
  DWORD code = 1;
  GetExitCodeProcess(process, &code);
  CloseHandle(read);
  CloseHandle(pi.hThread);
  CloseHandle(process);
  return code == 0 ? out : "";
}

// At least two Devanagari (U+0900–097F) or Tamil (U+0B80–0BFF) characters: a lone one
// is usually noise. In UTF-8 both blocks start E0 A4/A5 and E0 AE/AF.
bool IsIndicWord(const std::string& w) {
  int count = 0;
  for (size_t i = 0; i + 1 < w.size(); i++) {
    const auto b0 = static_cast<unsigned char>(w[i]);
    const auto b1 = static_cast<unsigned char>(w[i + 1]);
    if (b0 == 0xE0 && (b1 == 0xA4 || b1 == 0xA5 || b1 == 0xAE || b1 == 0xAF) && ++count >= 2) return true;
  }
  return false;
}

std::string WithoutJoiners(std::string w) {
  for (const char* j : {"\xE2\x80\x8C", "\xE2\x80\x8D"}) {  // zero-width (non-)joiner
    for (size_t at; (at = w.find(j)) != std::string::npos;) w.erase(at, 3);
  }
  return w;
}

// Tesseract TSV rows: level, page, block, paragraph, line, word, left, top, width,
// height, conf, text. Words below this confidence (0–100) are dropped: real text
// scores 80+, noise under 30.
std::vector<std::string> ParseIndicTsv(const std::string& tsv, bool indic_only) {
  constexpr double kMinConfidence = 60;
  std::vector<std::string> order;
  std::map<std::string, std::string> lines;
  std::set<std::string> indic;
  std::stringstream rows(tsv);
  std::string row;
  bool header = true;
  while (std::getline(rows, row)) {
    if (header) {
      header = false;
      continue;
    }
    if (!row.empty() && row.back() == '\r') row.pop_back();
    std::vector<std::string> c;
    std::stringstream cells(row);
    std::string cell;
    while (std::getline(cells, cell, '\t')) c.push_back(cell);
    if (c.size() < 12 || c[0] != "5") continue;
    double conf = -1;
    try {
      conf = std::stod(c[10]);
    } catch (...) {
      continue;
    }
    if (conf < kMinConfidence) continue;
    std::string word = WithoutJoiners(c[11]);
    const auto b = word.find_first_not_of(" \t");
    if (b == std::string::npos) continue;
    word = word.substr(b, word.find_last_not_of(" \t") - b + 1);
    const std::string key = c[2] + "." + c[3] + "." + c[4];
    auto it = lines.find(key);
    if (it == lines.end()) {
      order.push_back(key);
      lines[key] = word;
    } else {
      it->second += " " + word;
    }
    if (IsIndicWord(word)) indic.insert(key);
  }
  std::vector<std::string> out;
  for (const auto& k : order) {
    if (!indic_only || indic.count(k)) out.push_back(lines[k]);
  }
  return out;
}

// With |english|, there is no Windows OCR language on this PC: Tesseract reads English
// too, and every confident line is kept.
std::vector<std::string> IndicLines(const wgi::SoftwareBitmap& bitmap, bool english) {
  const auto c = IndicConfigNow();
  if (!c) return {};
  wchar_t dir[MAX_PATH];
  const DWORD n = GetTempPathW(MAX_PATH, dir);
  if (n == 0 || n > MAX_PATH) return {};
  const std::wstring png = std::wstring(dir, n) + L"sfs-ocr-" + std::to_wstring(GetCurrentProcessId()) + L"-" +
                           std::to_wstring(g_indic_counter.fetch_add(1)) + L".png";
  std::vector<std::string> out;
  try {
    if (WritePng(bitmap, png)) {
      const std::wstring command = L"\"" + c->bin + L"\" \"" + png + L"\" stdout -l " + (english ? L"eng+" : L"") + c->languages +
                                   L" --tessdata-dir \"" + c->tessdata + L"\" --psm 3 -c tessedit_create_tsv=1";
      out = ParseIndicTsv(RunCapture(command), !english);
    }
  } catch (...) {
  }
  DeleteFileW(png.c_str());
  return out;
}

// Video frames smaller than this are enlarged before OCR (see Decode); pictures use
// kPictureOcrMinSide.
constexpr uint32_t kOcrMinSide = 1800;

// Pictures smaller than this (longest side, pixels) aren't analysed – as on macOS.
// Measured on 3,000 real PNGs: below 32 px (27 % of them, nearly all icons) OCR read only
// shape guesses ("X", "Q", "+") and the classifier gave false labels. The name stays
// searchable.
constexpr uint32_t kMinPictureSide = 32;

// From this size up the classifier also looks at the centre crop – as macOS takes its
// close-ups from 256 px: below it they only added false labels while doubling the time.
constexpr uint32_t kMinCentreCropSide = 256;

// Pictures (PNG, JPG…) are read by OCR at this size, not the file's own: shrunk in
// memory, the file itself is never changed. Windows OCR time grows with the pixels, and
// at 2600 px (enlarged to 1800) a PNG took several times longer than on macOS. Text of a
// 1080x2400 phone or 1920x1080 desktop screenshot stays 20+ px tall at 1800.
constexpr uint32_t kPictureOcrMaxSide = 1800;
// Small pictures are enlarged (up to 2.5x) only towards this, not 1800: a 400-480 px
// picture is still enlarged as much as before; larger ones less, as their text is larger.
constexpr uint32_t kPictureOcrMinSide = 1200;

uint32_t OcrMaxSide();
// Size pictures are read at (see kPictureOcrMaxSide).
uint32_t PictureOcrMaxSide() { return (std::min)(OcrMaxSide(), kPictureOcrMaxSide); }

// Camera photos are 4000+ px; text stays readable at 2600 and OCR takes about half as long.
uint32_t OcrMaxSide() {
  try {
    return (std::min)(winrt::Windows::Media::Ocr::OcrEngine::MaxImageDimension(), 2600u);
  } catch (...) {
    return 2600u;
  }
}

// Windows OCR's lines, then any Hindi / Tamil lines Tesseract reads in the same picture.
std::string Ocr(const wgi::SoftwareBitmap& bitmap) {
  std::string text;
  auto engine = OcrEngineForThread();
  if (engine) {
    auto result = engine.RecognizeAsync(bitmap).get();
    std::wstring out;
    for (const auto& line : result.Lines()) {
      if (!out.empty()) out += L"\n";
      out += line.Text().c_str();
    }
    text = winrt::to_string(out);
  }
  for (const auto& l : IndicLines(bitmap, !engine)) {
    if (!text.empty()) text += "\n";
    text += l;
  }
  return text;
}

// Darker than this (0-255) turns black, the rest white. Measured on shopping-app
// screenshots: Windows OCR skipped the large bold prices (next to struck-out prices and
// coloured arrows) entirely, and read them in this black-and-white version.
constexpr uint32_t kBlackAndWhiteCut = 170;

// Pixels of an upright BGRA bitmap.
struct Pixels {
  uint32_t width = 0;
  uint32_t height = 0;
  std::vector<uint8_t> bgra;
};

Pixels ReadPixels(const wgi::SoftwareBitmap& bitmap) {
  Pixels p;
  p.width = static_cast<uint32_t>(bitmap.PixelWidth());
  p.height = static_cast<uint32_t>(bitmap.PixelHeight());
  wss::Buffer buffer(p.width * p.height * 4);
  bitmap.CopyToBuffer(buffer);
  p.bgra.assign(buffer.data(), buffer.data() + static_cast<size_t>(p.width) * p.height * 4);
  return p;
}

// |p| scaled down (box filter, like the decoder's Fant) so its long side is at most
// |max_side|; returned as is when already that small. Done in memory from pixels
// already decoded: decoding the PNG again (inflating all of it) cost more.
Pixels Shrink(const Pixels& p, uint32_t max_side) {
  const uint32_t long_side = (std::max)(p.width, p.height);
  if (max_side == 0 || long_side <= max_side || p.bgra.empty()) return p;
  const double s = static_cast<double>(max_side) / long_side;
  Pixels o;
  o.width = (std::max)(1u, static_cast<uint32_t>(std::lround(p.width * s)));
  o.height = (std::max)(1u, static_cast<uint32_t>(std::lround(p.height * s)));
  o.bgra.resize(static_cast<size_t>(o.width) * o.height * 4);
  for (uint32_t y = 0; y < o.height; y++) {
    const uint32_t y0 = static_cast<uint32_t>(static_cast<uint64_t>(y) * p.height / o.height);
    const uint32_t y1 = (std::max)(y0 + 1, static_cast<uint32_t>(static_cast<uint64_t>(y + 1) * p.height / o.height));
    for (uint32_t x = 0; x < o.width; x++) {
      const uint32_t x0 = static_cast<uint32_t>(static_cast<uint64_t>(x) * p.width / o.width);
      const uint32_t x1 = (std::max)(x0 + 1, static_cast<uint32_t>(static_cast<uint64_t>(x + 1) * p.width / o.width));
      uint32_t sum[4] = {0, 0, 0, 0};
      for (uint32_t sy = y0; sy < y1; sy++) {
        const uint8_t* row = &p.bgra[(static_cast<size_t>(sy) * p.width + x0) * 4];
        for (uint32_t sx = x0; sx < x1; sx++, row += 4) {
          sum[0] += row[0];
          sum[1] += row[1];
          sum[2] += row[2];
          sum[3] += row[3];
        }
      }
      const uint32_t n = (y1 - y0) * (x1 - x0);
      uint8_t* out = &o.bgra[(static_cast<size_t>(y) * o.width + x) * 4];
      for (int c = 0; c < 4; c++) out[c] = static_cast<uint8_t>((sum[c] + n / 2) / n);
    }
  }
  return o;
}

wgi::SoftwareBitmap BlackAndWhite(const Pixels& p) {
  const uint32_t size = p.width * p.height * 4;
  wss::Buffer buffer(size);
  buffer.Length(size);
  uint8_t* px = buffer.data();
  const uint8_t* src = p.bgra.data();
  for (uint32_t i = 0; i < size; i += 4) {
    const uint32_t v = (114 * src[i] + 587 * src[i + 1] + 299 * src[i + 2]) / 1000;  // BGRA
    const uint8_t bw = v < kBlackAndWhiteCut ? 0 : 255;
    px[i] = px[i + 1] = px[i + 2] = bw;
    px[i + 3] = 255;
  }
  return wgi::SoftwareBitmap::CreateCopyFromBuffer(buffer, wgi::BitmapPixelFormat::Bgra8, p.width, p.height,
                                                   wgi::BitmapAlphaMode::Premultiplied);
}

std::vector<std::string> SplitLines(const std::string& text);  // below

// The black-and-white look is for screenshots (the bold prices it was added for): from
// this size up (longest side, before enlarging), and only when the first look read at
// least a few letters or digits. Icons and UI pieces "read" as one shape ("X", "+",
// "Q") – a second full OCR of them, enlarged 2.5x, found nothing more.
constexpr uint32_t kBlackAndWhiteMinSide = 400;
constexpr size_t kBlackAndWhiteMinChars = 4;

// The black-and-white look is made at most this size (longest side), and never from the
// enlarged picture: it is for large bold text (prices), readable at this size. At up to
// 2600 px (and 2.5x enlarged) it was a second full-size OCR of every screenshot with
// text – about half of a PNG's time on Windows.
constexpr uint32_t kBlackAndWhiteMaxSide = 1400;

bool WorthSecondLook(const std::string& text, uint32_t side) {
  if (side > 0 && side < kBlackAndWhiteMinSide) return false;
  size_t n = 0;
  for (unsigned char c : text) {
    if (std::isalnum(c) || c >= 0x80) n++;  // UTF-8 letters count too
  }
  return n >= kBlackAndWhiteMinChars;
}

// Pictures: the normal reading, then lines a black-and-white look adds – only when
// [WorthSecondLook]: a photo without text, or an icon, is not read twice. [side]: the
// picture's longest side as stored (0 = unknown: always worth it if text was read).
// [pixels]: |bitmap|'s pixels when already read (else read here, only if needed).
// [bw_ms]: time the second look took, when given.
std::string OcrPicture(const wgi::SoftwareBitmap& bitmap, uint32_t side = 0, int64_t* bw_ms = nullptr,
                       const Pixels* pixels = nullptr) {
  std::string text = Ocr(bitmap);
  auto engine = OcrEngineForThread();
  if (text.empty() || !engine || !WorthSecondLook(text, side)) return text;
  const auto started = std::chrono::steady_clock::now();
  try {
    const auto lines = SplitLines(text);
    std::set<std::string> seen(lines.begin(), lines.end());
    const uint32_t bw_side = side > 0 ? (std::min)(side, kBlackAndWhiteMaxSide) : kBlackAndWhiteMaxSide;
    const Pixels look = pixels ? Shrink(*pixels, bw_side) : Shrink(ReadPixels(bitmap), bw_side);
    auto result = engine.RecognizeAsync(BlackAndWhite(look)).get();
    for (const auto& line : result.Lines()) {
      const std::string l = winrt::to_string(line.Text());
      if (l.empty() || !seen.insert(l).second) continue;
      text += "\n";
      text += l;
    }
  } catch (...) {
  }
  if (bw_ms) *bw_ms = MsSince(started);
  return text;
}

bool EndsWithPdf(const std::string& path) {
  if (path.size() < 4) return false;
  std::string ext = path.substr(path.size() - 4);
  std::transform(ext.begin(), ext.end(), ext.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return ext == ".pdf";
}

// Pages without a text layer: render each and read it. |only|: 0-based pages to read
// (the scanned pages of a PDF that has text elsewhere); empty reads every page.
std::string OcrPdf(const std::string& path, const std::vector<uint32_t>& only = {}) {
  // A guard against runaway files only, never a shortcut: 30 pages left the rest of
  // long scans unsearchable.
  constexpr uint32_t kMaxPages = 2000;
  auto file = wst::StorageFile::GetFileFromPathAsync(winrt::to_hstring(path)).get();
  auto doc = winrt::Windows::Data::Pdf::PdfDocument::LoadFromFileAsync(file).get();
  std::string out;
  const uint32_t count = doc.PageCount();
  std::vector<uint32_t> wanted;
  if (only.empty()) {
    for (uint32_t i = 0; i < count; i++) wanted.push_back(i);
  } else {
    for (uint32_t i : only) {
      if (i < count) wanted.push_back(i);
    }
  }
  if (wanted.size() > kMaxPages) wanted.resize(kMaxPages);

  // One page: rendered to an uncompressed bitmap (BMP: PNG was compressed only to be
  // unpacked again at once), then read. A page that fails leaves only itself out.
  auto read_page = [doc](uint32_t i) -> std::string {
    try {
      auto page = doc.GetPage(i);
      const auto size = page.Size();
      const double long_side = (std::max)(size.Width, size.Height);
      winrt::Windows::Data::Pdf::PdfPageRenderOptions options;
      options.BitmapEncoderId(wgi::BitmapEncoder::BmpEncoderId());
      if (long_side > 0) {
        const double s = 2400.0 / long_side;  // ~2400 px on the long side, like macOS
        options.DestinationWidth(static_cast<uint32_t>(std::lround(size.Width * s)));
        options.DestinationHeight(static_cast<uint32_t>(std::lround(size.Height * s)));
      }
      wss::InMemoryRandomAccessStream stream;
      page.RenderToStreamAsync(stream, options).get();
      stream.Seek(0);
      return Ocr(Decode(stream, OcrMaxSide()));
    } catch (...) {
      return std::string();
    }
  };

  // The pages are read side by side on the page pool; their text is joined in page order.
  std::vector<std::string> texts(wanted.size());
  std::mutex done_mutex;
  std::condition_variable done_cv;
  size_t left = wanted.size();
  for (size_t k = 0; k < wanted.size(); k++) {
    ImagePool::Pages().Post([&, k]() {
      std::string text = read_page(wanted[k]);
      std::lock_guard<std::mutex> lock(done_mutex);
      texts[k] = std::move(text);
      if (--left == 0) done_cv.notify_one();
    });
  }
  {
    std::unique_lock<std::mutex> lock(done_mutex);
    done_cv.wait(lock, [&]() { return left == 0; });
  }
  for (const auto& text : texts) {
    if (text.empty()) continue;
    if (!out.empty()) out += "\n\n";
    out += text;
  }
  return out;
}

// ------------------------------------------------------------------ objects (Windows ML)

constexpr uint32_t kSide = 224;

// Bilinear resample of the source rectangle (sx, sy, sw, sh) into a normalised
// 3x224x224 RGB tensor, as MobileNetV2 expects (ImageNet mean / std).
std::vector<float> ToTensor(const Pixels& p, double sx, double sy, double sw, double sh) {
  static const float kMean[3] = {0.485f, 0.456f, 0.406f};
  static const float kStd[3] = {0.229f, 0.224f, 0.225f};
  std::vector<float> t(3 * kSide * kSide);
  const auto at = [&](uint32_t x, uint32_t y, int c) -> float {
    const size_t i = (static_cast<size_t>(y) * p.width + x) * 4;
    return static_cast<float>(p.bgra[i + 2 - c]);  // BGRA → R, G, B
  };
  for (uint32_t y = 0; y < kSide; y++) {
    const double fy = (std::min)(sy + (y + 0.5) * sh / kSide - 0.5, static_cast<double>(p.height - 1));
    const double cy = (std::max)(0.0, fy);
    const uint32_t y0 = static_cast<uint32_t>(cy);
    const uint32_t y1 = (std::min)(y0 + 1, p.height - 1);
    const float wy = static_cast<float>(cy - y0);
    for (uint32_t x = 0; x < kSide; x++) {
      const double fx = (std::min)(sx + (x + 0.5) * sw / kSide - 0.5, static_cast<double>(p.width - 1));
      const double cx = (std::max)(0.0, fx);
      const uint32_t x0 = static_cast<uint32_t>(cx);
      const uint32_t x1 = (std::min)(x0 + 1, p.width - 1);
      const float wx = static_cast<float>(cx - x0);
      for (int c = 0; c < 3; c++) {
        const float top = at(x0, y0, c) * (1 - wx) + at(x1, y0, c) * wx;
        const float bottom = at(x0, y1, c) * (1 - wx) + at(x1, y1, c) * wx;
        const float v = (top * (1 - wy) + bottom * wy) / 255.0f;
        t[static_cast<size_t>(c) * kSide * kSide + static_cast<size_t>(y) * kSide + x] = (v - kMean[c]) / kStd[c];
      }
    }
  }
  return t;
}

class Classifier {
 public:
  static Classifier& Instance() {
    static Classifier c;
    return c;
  }

  bool Available() {
    std::lock_guard<std::mutex> lock(mutex_);
    return Load();
  }

  // Class probabilities: the best of the whole picture squashed to a square and its
  // centre crop (tested on real photos: neither view wins every time). The centre crop
  // only when it shows something else: [centre] false (small pictures – see
  // kMinCentreCropSide) or a (nearly) square picture, whose centre crop is the picture.
  std::vector<float> Classify(const Pixels& p, bool centre = true) {
    std::vector<float> best;
    if (!Available() || p.width == 0 || p.height == 0) return best;
    auto session = SessionForThread();
    if (!session) return best;
    const double w = p.width, h = p.height, s = (std::min)(w, h);
    std::vector<std::vector<float>> views{ToTensor(p, 0, 0, w, h)};
    if (centre && s / (std::max)(w, h) < 0.95) views.push_back(ToTensor(p, (w - s) / 2, (h - s) / 2, s, s));
    for (const auto& view : views) {
      std::vector<float> probs = Run(session, view);
      if (best.empty()) {
        best = probs;
      } else {
        for (size_t i = 0; i < best.size() && i < probs.size(); i++) best[i] = (std::max)(best[i], probs[i]);
      }
    }
    return best;
  }

 private:
  bool Load() {
    if (tried_) return model_ != nullptr;
    tried_ = true;
    try {
      wchar_t exe[MAX_PATH];
      const DWORD n = GetModuleFileNameW(nullptr, exe, MAX_PATH);
      std::wstring dir(exe, n);
      dir = dir.substr(0, dir.find_last_of(L"\\/"));
      model_ = wai::LearningModel::LoadFromFilePath(dir + L"\\data\\models\\mobilenetv2-7.onnx");
      input_ = model_.InputFeatures().GetAt(0).Name();
      output_ = model_.OutputFeatures().GetAt(0).Name();
    } catch (...) {
      model_ = nullptr;
    }
    return model_ != nullptr;
  }

  // One session per image thread (2-4, long-lived – see ImagePool), sharing the loaded
  // model: pictures are classified side by side instead of queueing for a single one.
  wai::LearningModelSession SessionForThread() {
    thread_local wai::LearningModelSession session{nullptr};
    thread_local bool tried = false;
    if (!tried) {
      tried = true;
      try {
        session = wai::LearningModelSession(model_, wai::LearningModelDevice(wai::LearningModelDeviceKind::Cpu));
      } catch (...) {
        session = nullptr;
      }
    }
    return session;
  }

  std::vector<float> Run(const wai::LearningModelSession& session, const std::vector<float>& tensor) {
    wai::LearningModelBinding binding(session);
    binding.Bind(input_, wai::TensorFloat::CreateFromArray({1, 3, kSide, kSide}, tensor));
    auto result = session.Evaluate(binding, L"");
    auto out = result.Outputs().Lookup(output_).as<wai::TensorFloat>().GetAsVectorView();
    std::vector<float> logits(out.Size());
    out.GetMany(0, logits);
    // Softmax.
    const float top = *std::max_element(logits.begin(), logits.end());
    double sum = 0;
    for (auto& v : logits) {
      v = std::exp(v - top);
      sum += v;
    }
    for (auto& v : logits) v = static_cast<float>(v / sum);
    return logits;
  }

  std::mutex mutex_;  // guards loading the model only
  bool tried_ = false;
  wai::LearningModel model_{nullptr};
  winrt::hstring input_;
  winrt::hstring output_;
};

// ------------------------------------------------------------------ faces

// Faces are looked for at most this size (longest side): a face 1/30 of a 1280 px
// picture is still ~40 px, above what the detector finds.
constexpr uint32_t kFaceSide = 1280;

// Faces in the picture (Windows.Media.FaceAnalysis, built into Windows), or -1 when
// the detector isn't available. The classifier has no person class: without this,
// "people" was guessed from clothing alone (a necklace on a stand, a book cover).
int CountFaces(const Pixels& p, uint32_t side) {
  thread_local winrt::Windows::Media::FaceAnalysis::FaceDetector detector{nullptr};
  thread_local bool tried = false;
  if (!tried) {
    tried = true;
    try {
      if (winrt::Windows::Media::FaceAnalysis::FaceDetector::IsSupported()) {
        detector = winrt::Windows::Media::FaceAnalysis::FaceDetector::CreateAsync().get();
      }
    } catch (...) {
      detector = nullptr;
    }
  }
  if (!detector || p.bgra.empty()) return -1;
  // Never from the enlarged picture: its size as stored, at most kFaceSide.
  const Pixels g = Shrink(p, side > 0 ? (std::min)(side, kFaceSide) : kFaceSide);
  const uint32_t n = g.width * g.height;
  wss::Buffer buffer(n);
  buffer.Length(n);
  uint8_t* gray = buffer.data();
  for (uint32_t i = 0; i < n; i++) {
    const uint8_t* px = &g.bgra[static_cast<size_t>(i) * 4];
    gray[i] = static_cast<uint8_t>((114 * px[0] + 587 * px[1] + 299 * px[2]) / 1000);  // BGRA
  }
  const auto bitmap =
      wgi::SoftwareBitmap::CreateCopyFromBuffer(buffer, wgi::BitmapPixelFormat::Gray8, g.width, g.height);
  return static_cast<int>(detector.DetectFacesAsync(bitmap).get().Size());
}

// Top classes as [["imagenet:<id>", p], …]; Dart maps them onto search words.
EncodableList TopClasses(const std::vector<float>& probs, size_t count) {
  std::vector<size_t> order(probs.size());
  for (size_t i = 0; i < order.size(); i++) order[i] = i;
  const size_t n = (std::min)(count, order.size());
  std::partial_sort(order.begin(), order.begin() + n, order.end(),
                    [&](size_t a, size_t b) { return probs[a] > probs[b]; });
  EncodableList out;
  for (size_t k = 0; k < n; k++) {
    if (probs[order[k]] < 0.01f) break;
    out.push_back(EncodableList{EncodableValue("imagenet:" + std::to_string(order[k])),
                                EncodableValue(static_cast<double>(probs[order[k]]))});
  }
  return out;
}

EncodableValue AnalyzeImage(const std::string& path, const std::vector<uint32_t>& pages = {}) {
  EncodableMap out{{EncodableValue("text"), EncodableValue(std::string())},
                   {EncodableValue("labels"), EncodableValue(EncodableList())}};
  if (EndsWithPdf(path)) {
    out[EncodableValue("text")] = EncodableValue(OcrPdf(path, pages));
    return EncodableValue(out);
  }
  // Time per step, sent back with the result: Dart writes averages to the analysis log.
  int64_t open_ms = 0, decode_ms = 0, ocr_ms = 0, bw_ms = 0, classify_ms = 0, faces_ms = 0;
  auto t = std::chrono::steady_clock::now();
  const auto timings = [&]() {
    out[EncodableValue("ms")] = EncodableValue(EncodableMap{
        {EncodableValue("open"), EncodableValue(open_ms)},
        {EncodableValue("decode"), EncodableValue(decode_ms)},
        {EncodableValue("ocr"), EncodableValue(ocr_ms)},
        {EncodableValue("bw"), EncodableValue(bw_ms)},
        {EncodableValue("classify"), EncodableValue(classify_ms)},
        {EncodableValue("faces"), EncodableValue(faces_ms)},
    });
    return EncodableValue(out);
  };
  auto stream = OpenFile(path);
  // Opened and its header read once; the size decides how much work the picture gets.
  wgi::BitmapDecoder decoder{nullptr};
  try {
    decoder = wgi::BitmapDecoder::CreateAsync(stream).get();
  } catch (...) {
    return EncodableValue(out);
  }
  open_ms = MsSince(t);
  const uint32_t side = (std::max)(decoder.PixelWidth(), decoder.PixelHeight());
  // Icons and bullets: only shape guesses and false labels come out of them.
  if (side > 0 && side < kMinPictureSide) return timings();
  // Decoded once: OCR reads the bitmap, the black-and-white look and the classifier's
  // preview are shrunk from its pixels in memory.
  Pixels pixels;
  try {
    t = std::chrono::steady_clock::now();
    const auto bitmap = Decode(decoder, PictureOcrMaxSide(), kPictureOcrMinSide);
    pixels = ReadPixels(bitmap);
    decode_ms += MsSince(t);
    t = std::chrono::steady_clock::now();
    out[EncodableValue("text")] = EncodableValue(OcrPicture(bitmap, side, &bw_ms, &pixels));
    ocr_ms = MsSince(t) - bw_ms;
  } catch (...) {
  }
  try {
    t = std::chrono::steady_clock::now();
    out[EncodableValue("faces")] = EncodableValue(CountFaces(pixels, side));
    faces_ms = MsSince(t);
  } catch (...) {
  }
  try {
    t = std::chrono::steady_clock::now();
    // ("small" is a macro in the Windows headers.)
    const Pixels preview = pixels.bgra.empty() ? ReadPixels(Decode(decoder, 448)) : Shrink(pixels, side > 0 ? (std::min)(side, 448u) : 448u);
    pixels = Pixels();  // the full-size copy is not needed any more
    decode_ms += MsSince(t);
    t = std::chrono::steady_clock::now();
    out[EncodableValue("labels")] = EncodableValue(
        TopClasses(Classifier::Instance().Classify(preview, side >= kMinCentreCropSide), 20));
    classify_ms = MsSince(t);
  } catch (...) {
  }
  return timings();
}

// ------------------------------------------------------------------ video frames

std::vector<std::string> SplitLines(const std::string& text) {
  std::vector<std::string> lines;
  std::stringstream ss(text);
  std::string line;
  while (std::getline(ss, line)) {
    const auto b = line.find_first_not_of(" \t\r");
    if (b == std::string::npos) continue;
    const auto e = line.find_last_not_of(" \t\r");
    lines.push_back(line.substr(b, e - b + 1));
  }
  return lines;
}

void SendVideoProgress(const std::string& path, double fraction);

// ------------------------------------------------------------------ speech (SAPI)
//
// Windows has no modern speech-to-text for files, but its desktop speech engine
// ("Microsoft Speech Recognizer", SAPI 5) can transcribe a WAV file offline. The audio
// is taken out of the video with Windows' own transcoder, then read word by word.

constexpr uint32_t kSpeechRate = 16000;  // 16 kHz, mono, 16-bit: what the engine works in

// The default speech recognizer installed on this PC, or null.
winrt::com_ptr<ISpObjectToken> DefaultRecognizerToken() {
  winrt::com_ptr<ISpObjectTokenCategory> category;
  if (FAILED(CoCreateInstance(__uuidof(SpObjectTokenCategory), nullptr, CLSCTX_ALL, IID_PPV_ARGS(category.put()))) ||
      FAILED(category->SetId(SPCAT_RECOGNIZERS, FALSE))) {
    return nullptr;
  }
  wchar_t* id = nullptr;
  if (FAILED(category->GetDefaultTokenId(&id)) || !id) return nullptr;
  winrt::com_ptr<ISpObjectToken> token;
  const bool ok = SUCCEEDED(CoCreateInstance(__uuidof(SpObjectToken), nullptr, CLSCTX_ALL, IID_PPV_ARGS(token.put()))) &&
                  SUCCEEDED(token->SetId(nullptr, id, FALSE));
  CoTaskMemFree(id);
  return ok ? token : nullptr;
}

// Can this PC transcribe speech at all? (Checked once.)
bool SpeechAvailable() {
  static const bool available = []() {
    try {
      return DefaultRecognizerToken() != nullptr;
    } catch (...) {
      return false;
    }
  }();
  return available;
}

std::wstring TempWavPath() {
  wchar_t dir[MAX_PATH];
  const DWORD n = GetTempPathW(MAX_PATH, dir);
  static std::atomic<int> counter{0};
  return std::wstring(dir, n) + L"sfs-speech-" + std::to_wstring(GetCurrentProcessId()) + L"-" +
         std::to_wstring(counter++) + L".wav";
}

// The video's sound as a 16 kHz mono WAV file; false if it has none or can't be read.
bool ExtractAudio(const std::string& video, const std::wstring& wav) {
  namespace mp = winrt::Windows::Media::MediaProperties;
  auto src = wst::StorageFile::GetFileFromPathAsync(winrt::to_hstring(video)).get();
  const auto slash = wav.find_last_of(L"\\/");
  auto folder = wst::StorageFolder::GetFolderFromPathAsync(wav.substr(0, slash)).get();
  auto dst = folder.CreateFileAsync(wav.substr(slash + 1), wst::CreationCollisionOption::ReplaceExisting).get();
  auto profile = mp::MediaEncodingProfile::CreateWav(mp::AudioEncodingQuality::Low);
  profile.Audio(mp::AudioEncodingProperties::CreatePcm(kSpeechRate, 1, 16));
  profile.Video(nullptr);
  winrt::Windows::Media::Transcoding::MediaTranscoder transcoder;
  auto prepared = transcoder.PrepareFileTranscodeAsync(src, dst, profile).get();
  if (!prepared.CanTranscode()) return false;
  prepared.TranscodeAsync().get();
  return true;
}

void ReleaseEvent(SPEVENT& e) {
  if (e.elParamType == SPET_LPARAM_IS_OBJECT || e.elParamType == SPET_LPARAM_IS_TOKEN) {
    if (e.lParam) reinterpret_cast<IUnknown*>(e.lParam)->Release();
  } else if (e.elParamType == SPET_LPARAM_IS_POINTER || e.elParamType == SPET_LPARAM_IS_STRING) {
    if (e.lParam) CoTaskMemFree(reinterpret_cast<void*>(e.lParam));
  }
  e.lParam = 0;
}

// Every recognised word with its own start time, like macOS: [{"t": s, "text": word}].
// |progress| gets 0–1 as the audio is worked through.
EncodableList Transcribe(const std::wstring& wav, double duration, const std::function<bool()>& stop,
                         const std::function<void(double)>& progress) {
  EncodableList out;
  auto token = DefaultRecognizerToken();
  if (!token) return out;
  winrt::com_ptr<ISpRecognizer> recognizer;
  winrt::check_hresult(
      CoCreateInstance(__uuidof(SpInprocRecognizer), nullptr, CLSCTX_ALL, IID_PPV_ARGS(recognizer.put())));
  winrt::check_hresult(recognizer->SetRecognizer(token.get()));
  winrt::com_ptr<ISpStream> stream;
  winrt::check_hresult(CoCreateInstance(__uuidof(SpStream), nullptr, CLSCTX_ALL, IID_PPV_ARGS(stream.put())));
  // No format given: it is read from the WAV header.
  winrt::check_hresult(stream->BindToFile(wav.c_str(), SPFM_OPEN_READONLY, nullptr, nullptr, 0));
  winrt::check_hresult(recognizer->SetInput(stream.get(), FALSE));

  winrt::com_ptr<ISpRecoContext> context;
  winrt::check_hresult(recognizer->CreateRecoContext(context.put()));
  const ULONGLONG interest = SPFEI(SPEI_RECOGNITION) | SPFEI(SPEI_END_SR_STREAM);
  winrt::check_hresult(context->SetInterest(interest, interest));
  winrt::check_hresult(context->SetNotifyWin32Event());
  const HANDLE ready = context->GetNotifyEventHandle();

  winrt::com_ptr<ISpRecoGrammar> grammar;
  winrt::check_hresult(context->CreateGrammar(1, grammar.put()));
  winrt::check_hresult(grammar->LoadDictation(nullptr, SPLO_STATIC));
  winrt::check_hresult(grammar->SetDictationState(SPRS_ACTIVE));
  recognizer->SetRecoState(SPRST_ACTIVE);

  const double bytes_per_second = kSpeechRate * 2.0;
  bool finished = false;
  while (!finished) {
    if (stop()) break;
    WaitForSingleObject(ready, 500);
    SPEVENT e{};
    ULONG fetched = 0;
    while (SUCCEEDED(context->GetEvents(1, &e, &fetched)) && fetched == 1) {
      if (e.eEventId == SPEI_END_SR_STREAM) finished = true;
      if (e.eEventId == SPEI_RECOGNITION && e.elParamType == SPET_LPARAM_IS_OBJECT && e.lParam) {
        auto* result = reinterpret_cast<ISpRecoResult*>(e.lParam);
        SPPHRASE* phrase = nullptr;
        if (SUCCEEDED(result->GetPhrase(&phrase)) && phrase) {
          const double start = static_cast<double>(phrase->ullAudioStreamPosition) / bytes_per_second;
          for (ULONG i = 0; i < phrase->Rule.ulCountOfElements; i++) {
            const auto& el = phrase->pElements[i];
            if (!el.pszDisplayText || !*el.pszDisplayText) continue;
            const double t = start + static_cast<double>(el.ulAudioTimeOffset) / 1e7;
            out.push_back(EncodableMap{{EncodableValue("t"), EncodableValue(t)},
                                       {EncodableValue("text"), EncodableValue(winrt::to_string(el.pszDisplayText))}});
          }
          if (duration > 0) progress((std::min)(1.0, start / duration));
          CoTaskMemFree(phrase);
        }
      }
      ReleaseEvent(e);
      fetched = 0;
    }
  }
  recognizer->SetRecoState(SPRST_INACTIVE);
  return out;
}

// What is said in the video, or nothing if speech can't be read here.
EncodableList VideoSpeech(const std::string& path, double duration, const std::function<bool()>& stop,
                          const std::function<void(double)>& progress) {
  if (!SpeechAvailable()) return {};
  const std::wstring wav = TempWavPath();
  EncodableList words;
  try {
    if (ExtractAudio(path, wav)) words = Transcribe(wav, duration, stop, progress);
  } catch (...) {
  }
  DeleteFileW(wav.c_str());
  return words;
}

// Text shown on screen, each new line timed to the frame where it first appears.
EncodableList AnalyzeVideo(const std::string& path, double budget_seconds) {
  using winrt::Windows::Foundation::TimeSpan;
  constexpr double kMaxFrames = 400;
  constexpr double kMinStep = 2.0;
  const auto deadline = std::chrono::steady_clock::now() +
                        std::chrono::milliseconds(static_cast<int64_t>(budget_seconds * 1000));

  EncodableList out;
  if (!OcrEngineForThread() && !IndicReady()) return out;
  auto file = wst::StorageFile::GetFileFromPathAsync(winrt::to_hstring(path)).get();
  auto clip = winrt::Windows::Media::Editing::MediaClip::CreateFromFileAsync(file).get();
  const double duration = std::chrono::duration<double>(clip.OriginalDuration()).count();
  if (!(duration > 0)) return out;

  winrt::Windows::Media::Editing::MediaComposition composition;
  composition.Clips().Append(clip);
  int32_t width = 1280, height = 720;
  try {
    const auto props = clip.GetVideoEncodingProperties();
    if (props.Width() > 0 && props.Height() > 0) {
      const double s = (std::min)(1.0, 1920.0 / (std::max)(props.Width(), props.Height()));
      width = static_cast<int32_t>(std::lround(props.Width() * s));
      height = static_cast<int32_t>(std::lround(props.Height() * s));
    }
  } catch (...) {
  }

  const double step = (std::max)(kMinStep, duration / kMaxFrames);
  std::set<std::string> previous;
  // With speech, frames are the first 40 % of the progress and speech the rest.
  const bool speaks = SpeechAvailable();
  const double frame_share = speaks ? 0.4 : 1.0;
  double reported = -1;
  const auto report = [&](double f) {
    if (f - reported >= 0.01 || f >= 1) {  // at most every 1 %
      reported = f;
      SendVideoProgress(path, f);
    }
  };
  const auto stop = [&]() { return g_video_cancelled.load() || std::chrono::steady_clock::now() > deadline; };
  report(0);
  for (double t = (std::min)(0.5, duration / 2); t < duration; t += step) {
    if (stop()) break;
    report(t / duration * frame_share);
    try {
      const auto at = std::chrono::duration_cast<TimeSpan>(std::chrono::duration<double>(t));
      auto frame = composition
                       .GetThumbnailAsync(at, width, height,
                                          // Keyframes decode directly – an exact frame
                                          // means decoding from the previous keyframe,
                                          // seconds per frame.
                                          winrt::Windows::Media::Editing::VideoFramePrecision::NearestKeyFrame)
                       .get();
      const auto lines = SplitLines(Ocr(Decode(frame, OcrMaxSide(), kOcrMinSide)));
      std::string fresh;
      for (const auto& l : lines) {
        if (previous.count(l)) continue;
        if (!fresh.empty()) fresh += "\n";
        fresh += l;
      }
      if (!fresh.empty()) {
        out.push_back(EncodableMap{{EncodableValue("t"), EncodableValue(t)},
                                   {EncodableValue("text"), EncodableValue(fresh)}});
      }
      previous = std::set<std::string>(lines.begin(), lines.end());
    } catch (...) {
      // An unreadable frame – try the next one.
    }
  }
  if (speaks && !stop()) {
    // Spoken words first, then on-screen text – each run in time order, as on macOS.
    EncodableList words = VideoSpeech(path, duration, stop, [&](double f) { report(frame_share + f * (1 - frame_share)); });
    words.insert(words.end(), out.begin(), out.end());
    return words;
  }
  return out;
}

// ------------------------------------------------------------------ channels

void HandleOcr(const flutter::MethodCall<EncodableValue>& call, std::unique_ptr<Result> result) {
  const std::string& method = call.method_name();
  if (method == "isAvailable") {
    auto r = Share(std::move(result));
    RunInBackground([r]() {
      bool ok = false;
      try {
        ok = OcrEngineForThread() != nullptr || IndicReady() || Classifier::Instance().Available();
      } catch (...) {
      }
      Reply([r, ok]() { r->Success(EncodableValue(ok)); });
    });
    return;
  }
  if (method == "configureIndic") {
    const std::string* bin = StringArg(call, "bin");
    const std::string* tessdata = StringArg(call, "tessdata");
    const std::string* languages = StringArg(call, "languages");
    if (!bin || !tessdata || !languages) {
      result->Error("bad_args", "bin, tessdata, languages required");
      return;
    }
    ConfigureIndic(*bin, *tessdata, *languages);
    result->Success();
    return;
  }
  if (method == "power") {
    // On battery, charge, battery saver: Dart slows its readers down on low power.
    const PowerState p = ReadPower();
    result->Success(EncodableValue(EncodableMap{{EncodableValue("onBattery"), EncodableValue(p.on_battery)},
                                                {EncodableValue("percent"), EncodableValue(p.percent)},
                                                {EncodableValue("saver"), EncodableValue(p.saver)}}));
    return;
  }
  if (method == "info") {
    // Which OCR language is in use ("" = none installed) and whether objects are recognised.
    auto r = Share(std::move(result));
    RunInBackground([r]() {
      std::string lang;
      bool objects = false;
      try {
        if (auto e = OcrEngineForThread()) lang = winrt::to_string(e.RecognizerLanguage().LanguageTag());
      } catch (...) {
      }
      try {
        objects = Classifier::Instance().Available();
      } catch (...) {
      }
      Reply([r, lang, objects]() {
        r->Success(EncodableValue(EncodableMap{{EncodableValue("ocrLanguage"), EncodableValue(lang)},
                                               {EncodableValue("objects"), EncodableValue(objects)}}));
      });
    });
    return;
  }
  if (method != "recognize" && method != "analyzeImage") {
    result->NotImplemented();
    return;
  }
  const std::string* path = StringArg(call, "path");
  if (!path) {
    result->Error("bad_args", "path required");
    return;
  }
  auto r = Share(std::move(result));
  const bool full = method == "analyzeImage";
  ImagePool::Instance().Post([r, p = *path, full, pages = PagesArg(call)]() {
    EncodableValue value = full ? EncodableValue(EncodableMap{}) : EncodableValue(std::string());
    try {
      if (full) {
        value = AnalyzeImage(p, pages);
      } else {
        value = EncodableValue(EndsWithPdf(p) ? OcrPdf(p, pages) : OcrPicture(Decode(OpenFile(p), PictureOcrMaxSide(), kPictureOcrMinSide)));
      }
    } catch (...) {
    }
    Reply([r, value]() { r->Success(value); });
  });
}

// One video at a time, like macOS.
std::mutex g_video_mutex;

void HandleVideo(const flutter::MethodCall<EncodableValue>& call, std::unique_ptr<Result> result) {
  const std::string& method = call.method_name();
  if (method == "isAvailable") {
    auto r = Share(std::move(result));
    RunInBackground([r]() {
      bool ok = false;
      try {
        ok = OcrEngineForThread() != nullptr || IndicReady();
      } catch (...) {
      }
      Reply([r, ok]() { r->Success(EncodableValue(ok)); });
    });
    return;
  }
  if (method == "cancel") {
    g_video_cancelled = true;
    result->Success();
    return;
  }
  if (method == "speechStatus") {
    // No permission prompt on Windows: speech is read whenever an engine is installed.
    auto r = Share(std::move(result));
    RunInBackground([r]() {
      const bool ok = SpeechAvailable();
      Reply([r, ok]() { r->Success(EncodableValue(std::string(ok ? "granted" : "unavailable"))); });
    });
    return;
  }
  if (method != "analyze") {
    result->NotImplemented();
    return;
  }
  const std::string* path = StringArg(call, "path");
  if (!path) {
    result->Error("bad_args", "path required");
    return;
  }
  const double budget = DoubleArg(call, "budgetSeconds", 600);
  g_video_cancelled = false;
  auto r = Share(std::move(result));
  RunInBackground([r, p = *path, budget]() {
    // Videos have the lowest priority: they never slow other files down.
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_LOWEST);
    std::lock_guard<std::mutex> lock(g_video_mutex);
    EncodableList segments;
    try {
      segments = AnalyzeVideo(p, budget);
    } catch (...) {
    }
    Reply([r, segments]() { r->Success(EncodableValue(segments)); });
  });
}

// How far the video being read has got, 0–1: the Search screen shows it as a percentage.
void SendVideoProgress(const std::string& path, double fraction) {
  Reply([path, fraction]() {
    if (!g_video_channel) return;
    g_video_channel->InvokeMethod(
        "progress", std::make_unique<EncodableValue>(EncodableMap{
                        {EncodableValue("path"), EncodableValue(path)},
                        {EncodableValue("fraction"), EncodableValue(fraction)},
                    }));
  });
}

}  // namespace

void Register(flutter::BinaryMessenger* messenger, HWND window) {
  g_window = window;
  const auto& codec = flutter::StandardMethodCodec::GetInstance();
  g_ocr_channel = std::make_unique<flutter::MethodChannel<EncodableValue>>(messenger, "smart_file_search/ocr", &codec);
  g_ocr_channel->SetMethodCallHandler(HandleOcr);
  g_video_channel =
      std::make_unique<flutter::MethodChannel<EncodableValue>>(messenger, "smart_file_search/video", &codec);
  g_video_channel->SetMethodCallHandler(HandleVideo);
  // Quitting: the window goes away at once while the index is saved behind it.
  g_window_channel =
      std::make_unique<flutter::MethodChannel<EncodableValue>>(messenger, "smart_file_search/window", &codec);
  g_window_channel->SetMethodCallHandler([](const flutter::MethodCall<EncodableValue>& call, std::unique_ptr<Result> result) {
    if (call.method_name() == "hide") {
      ShowWindow(g_window, SW_HIDE);
      result->Success();
    } else {
      result->NotImplemented();
    }
  });
}

bool HandleMessage(UINT message) {
  if (message != kReplyMessage) return false;
  std::deque<std::function<void()>> ready;
  {
    std::lock_guard<std::mutex> lock(g_reply_mutex);
    ready.swap(g_replies);
  }
  for (auto& fn : ready) fn();
  return true;
}

}  // namespace native_analysis
