// Page capture in the Screen Sharing helper (plans/cmux-next/browser-permissions-shared-helper.md).
// Chromium runs in cmux's process, so a capture it makes itself is charged to cmux: macOS asks
// for cmux's Screen Recording grant and makes cmux quit and reopen to apply it. With a fork that
// has the external capture API (include/cef_cmux.h, API 42) and a host that runs the helper, a
// getDisplayMedia() the person allowed is captured by the helper's worker instead
// (capture_client.h): the shim mints that capture's single-use consent, registers its grant as the
// request's capture source, and feeds the device Chromium opens for it with the worker's
// IOSurfaces. Chromium never calls ScreenCaptureKit for it.
//
// Pages' cameras and microphones (shim_devices.mm) run on the same worker: their devices are
// registered here too, camera frames come as display frames do, and microphone audio arrives on
// the client's audio thread and goes straight to the fork.
//
// Threads: the fork calls start and stop on a Chromium device thread; frames arrive on the
// client's frame thread and go straight to the fork; the worker's lines are handled on the UI
// thread, which passes them to the host's line callback. `state()` is guarded by `lock()`.

#include <Foundation/Foundation.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include "capture_client.h"
#include "include/base/cef_callback.h"
#include "include/cef_parser.h"
#include "include/cef_task.h"
#include "include/wrapper/cef_closure_task.h"
#include "permission_prompt_policy.h"
#include "shim_internal.h"

namespace cmux_shim {

namespace {

// The host's line callback for one worker (cmux_shim_capture_prepare).
struct LineSink {
  cmux_shim_capture_line_fn on_line = nullptr;
  void* context = nullptr;
};

// A page's camera or microphone streaming from the worker (shim_devices.mm): what the host is told
// when the helper may not use it.
struct MediaDevice {
  std::string kind;  // "camera" or "microphone"
  int browser = 0;
  std::string origin;
};

struct ExternalCapture {
  std::unique_ptr<cmux_capture::Client> client;
  // Which client the threads' posts belong to: a post of a replaced client is dropped.
  uint64_t generation = 0;
  // Where this generation's lines go, until the next prepare or ForgetCaptures releases it.
  LineSink sink;
  // Minted consents by grant, until the device Chromium opens for that grant starts (once).
  std::map<std::string, cmux_capture::Consent> consents;
  // Devices streaming from the worker; a device's id is its worker stream id.
  std::set<uint64_t> devices;
  // Those of them that are a page's camera or microphone.
  std::map<uint64_t, MediaDevice> media;
};

std::mutex& lock() {
  static auto* mutex = new std::mutex();
  return *mutex;
}

ExternalCapture& state() {
  static auto* value = new ExternalCapture();
  return *value;
}

// The fork's API version with external capture (CMUX-API.md): an engine below it never binds these
// calls, whatever symbols it exports.
constexpr int kExternalCaptureApi = 42;

// Set on the UI thread by ForgetCaptures, before CefShutdown: from then on the handler does
// nothing and the shim makes no capture call into the fork (CEF's state may be going away).
std::atomic<bool> g_shutting_down{false};

bool ShuttingDown() {
  return g_shutting_down.load(std::memory_order_acquire);
}

bool Supported() {
  const ForkApi& api = fork_api();
  return api.version >= kExternalCaptureApi && api.set_external_capture_handler && api.external_capture_frame &&
         api.external_capture_error && api.browser_set_display_capture_source;
}

// UI thread: a device's end, unless shutdown began.
void FailDeviceNow(uint64_t device, std::string reason) {
  if (!ShuttingDown()) fork_api().external_capture_error(device, reason.c_str());
}

// Ends a device with `reason` on a later UI-thread turn, never from inside the fork's own start or
// stop call. CEF runs no task posted after its shutdown, and the flag drops one that was queued.
void FailDevice(uint64_t device, const std::string& reason) {
  if (ShuttingDown()) return;
  CefPostTask(TID_UI, base::BindOnce(&FailDeviceNow, device, reason));
}

// Takes the client and its live devices out of the state (lock held), so the caller ends them
// outside the lock: destroying a client joins its threads.
std::unique_ptr<cmux_capture::Client> DetachClient(std::set<uint64_t>* devices) {
  ExternalCapture& s = state();
  *devices = std::move(s.devices);
  s.devices.clear();
  s.media.clear();
  s.consents.clear();
  return std::move(s.client);
}

// The host's line saying the helper may not use a page's camera or microphone: `reason` is
// "needs_grant" (macOS keeps the helper's access off) or "not_running" (no worker ran).
std::string DeviceOffLine(const MediaDevice& device, const char* reason) {
  return "{\"device_off\":{\"browser\":" + std::to_string(device.browser) + ",\"kind\":" +
         cmux_capture::JsonString(device.kind) + ",\"origin\":" + cmux_capture::JsonString(device.origin) +
         ",\"reason\":" + cmux_capture::JsonString(reason) + "}}";
}

// UI thread: a line of the shim's own to the host's line callback of `generation`, unless a later
// worker replaced it.
void SendHostLine(uint64_t generation, std::string line) {
  LineSink sink;
  {
    std::lock_guard<std::mutex> hold(lock());
    if (state().generation != generation) return;
    sink = state().sink;
  }
  if (sink.on_line) sink.on_line(sink.context, line.c_str());
}

// The fork keeps a track label of at most 256 bytes of UTF-8 and refuses a longer one
// (cmux_browser_set_display_capture_source): a long window title is cut at a character boundary.
std::string TrackLabel(const char* label) {
  constexpr size_t kMaxLabelBytes = 256;
  std::string text = label ? label : "";
  if (text.size() <= kMaxLabelBytes) return text;
  size_t end = kMaxLabelBytes;
  while (end > 0 && (static_cast<unsigned char>(text[end]) & 0xC0) == 0x80) --end;
  text.resize(end);
  return text;
}

void EndDevices(const std::set<uint64_t>& devices, const char* reason) {
  for (uint64_t device : devices) FailDevice(device, reason);
}

// UI thread: the host's last call for a sink (a NULL line), after which it never sees that context.
void ReleaseSink(LineSink sink) {
  if (sink.on_line) sink.on_line(sink.context, nullptr);
}

// A Chromium device thread: the device the fork made for a consented capture starts.
void StartDevice(void*, uint64_t device, const char* grant, int kind, int width, int, double frame_rate) {
  // Shutdown began: the device is never fed, and Chromium stops it with the rest.
  if (ShuttingDown()) return;
  std::string reason;
  {
    std::lock_guard<std::mutex> hold(lock());
    ExternalCapture& s = state();
    auto found = grant ? s.consents.find(grant) : s.consents.end();
    const char* wanted = kind == 1 ? "display" : kind == 2 ? "window" : nullptr;
    if (!wanted) {
      reason = "the helper captures only displays and windows";
    } else if (found == s.consents.end()) {
      reason = "no consent for this capture";
    } else if (found->second.kind != wanted) {
      s.consents.erase(found);
      reason = "the capture is not the one the person allowed";
    } else if (!s.client || !s.client->pid()) {
      s.consents.erase(found);
      reason = "the capture helper is not running";
    } else {
      cmux_capture::Consent consent = found->second;
      s.consents.erase(found);
      const int fps = frame_rate >= 1 ? std::min(60, static_cast<int>(std::lround(frame_rate))) : 30;
      if (s.client->Start(device, consent, fps, std::max(width, 0))) {
        s.devices.insert(device);
        return;
      }
      reason = "the capture helper's channel closed";
    }
  }
  FailDevice(device, reason);
}

void StopDevice(void*, uint64_t device) {
  if (ShuttingDown()) return;
  std::lock_guard<std::mutex> hold(lock());
  ExternalCapture& s = state();
  s.media.erase(device);
  if (s.devices.erase(device) && s.client) s.client->Stop(device);
}

const ForkExternalCaptureHandler& Handler() {
  static const ForkExternalCaptureHandler handler = {&StartDevice, &StopDevice};
  return handler;
}

// UI thread: one line of the worker of `generation`. Device ends go to Chromium; every line also
// goes to the host's line callback, which reads grants, source lists and refusals from it.
void HandleLine(uint64_t generation, std::string line) {
  CefRefPtr<CefValue> value = CefParseJSON(line, JSON_PARSER_RFC);
  CefRefPtr<CefDictionaryValue> object = value && value->GetType() == VTYPE_DICTIONARY ? value->GetDictionary() : nullptr;
  if (!object) return;
  std::set<uint64_t> ended;
  std::string reason;
  // Pages' cameras and microphones the helper may not use: the host tells the person.
  std::vector<std::string> off;
  LineSink sink;
  {
    std::lock_guard<std::mutex> hold(lock());
    ExternalCapture& s = state();
    if (s.generation != generation) return;
    sink = s.sink;
    for (const char* key : {"ended", "error"}) {
      CefRefPtr<CefDictionaryValue> body = object->GetDictionary(key);
      if (!body || !body->HasKey("id")) continue;
      // An error ends a device only when it answers a start: a `sources` id is the host's own counter, and the
      // same number as a running device.
      if (std::string(key) == "error" && body->GetString("of").ToString() != "start") continue;
      // JSON numbers parse as an int when they fit, else as a double.
      const uint64_t id = body->GetType("id") == VTYPE_INT ? static_cast<uint64_t>(body->GetInt("id"))
                                                            : static_cast<uint64_t>(body->GetDouble("id"));
      if (!s.devices.erase(id)) continue;
      ended.insert(id);
      reason = body->HasKey("reason") ? body->GetString("reason").ToString()
                                      : body->GetString("code").ToString() + ": " + body->GetString("message").ToString();
      auto media = s.media.find(id);
      if (media == s.media.end()) continue;
      if (std::string(key) == "error" && body->GetString("code").ToString() == "needs_grant") {
        off.push_back(DeviceOffLine(media->second, "needs_grant"));
      }
      s.media.erase(media);
    }
  }
  EndDevices(ended, reason.c_str());
  // Location lines go to Chromium's location source (shim_location.mm).
  LocationLine(object);
  // The sink is released only by a later UI-thread task (prepare, ForgetCaptures), never during this one.
  if (!sink.on_line) return;
  sink.on_line(sink.context, line.c_str());
  for (const std::string& device_off : off) sink.on_line(sink.context, device_off.c_str());
}

// The audio thread: the fork refused a quantum of microphone `device` (audio in another format than the stream's,
// or a device it already ended). The fork answers a page's getUserMedia() only at its first taken quantum, so a
// device still streaming from the worker ends now: the page gets NotReadableError instead of waiting for audio that
// never lands. A device Chromium already stopped is not ours any more and is left alone, so this runs once a device.
void RefuseAudio(uint64_t device) {
  if (ShuttingDown()) return;
  {
    std::lock_guard<std::mutex> hold(lock());
    ExternalCapture& s = state();
    if (!s.devices.erase(device)) return;
    s.media.erase(device);
    if (s.client) s.client->Stop(device);
  }
  FailDevice(device, "the helper's audio is not in the format the page asked for");
}

// UI thread: the worker of `generation` closed its channel (it exited or refused this process).
void WorkerGone(uint64_t generation) {
  std::set<uint64_t> devices;
  std::unique_ptr<cmux_capture::Client> client;
  LineSink sink;
  {
    std::lock_guard<std::mutex> hold(lock());
    if (state().generation != generation) return;
    client = DetachClient(&devices);
    sink = state().sink;
  }
  EndDevices(devices, "the capture helper ended");
  client.reset();
  LocationWorkerGone();
  if (sink.on_line) sink.on_line(sink.context, "{\"gone\":{}}");
}

}  // namespace

bool CaptureShuttingDown() {
  return ShuttingDown();
}

bool CaptureSupported() {
  return Supported();
}

void FailCaptureDevice(uint64_t device, const std::string& reason) {
  FailDevice(device, reason);
}

bool StartMediaInCaptureWorker(uint64_t device, const std::string& kind, const std::string& device_id, int browser_id,
                               const std::string& origin, const cmux_capture::StartOptions& options,
                               bool* not_running, std::string* reason) {
  *not_running = false;
  if (ShuttingDown()) {
    *reason = "cmux is quitting";
    return false;
  }
  std::lock_guard<std::mutex> hold(lock());
  ExternalCapture& s = state();
  if (!s.client || !s.client->pid()) {
    *not_running = true;
    *reason = "the capture helper is not running";
    return false;
  }
  // The consent never leaves this lock: minted for this device start, sent once.
  const cmux_capture::Consent consent = s.client->Mint(kind, kind + ":" + device_id, browser_id, origin);
  if (!s.client->Start(device, consent, options)) {
    *reason = "the capture helper's channel closed";
    return false;
  }
  s.devices.insert(device);
  s.media[device] = MediaDevice{kind, browser_id, origin};
  return true;
}

void StopCaptureDevice(uint64_t device) {
  StopDevice(nullptr, device);
}

void TellHostDeviceOff(int browser_id, const std::string& kind, const std::string& origin, const char* reason) {
  if (ShuttingDown()) return;
  uint64_t generation;
  {
    std::lock_guard<std::mutex> hold(lock());
    generation = state().generation;
  }
  CefPostTask(TID_UI, base::BindOnce(&SendHostLine, generation, DeviceOffLine(MediaDevice{kind, browser_id, origin}, reason)));
}

bool SendToCaptureWorker(const std::string& line) {
  std::lock_guard<std::mutex> hold(lock());
  ExternalCapture& s = state();
  return !ShuttingDown() && s.client && s.client->pid() && s.client->Send(line);
}

bool OpenLocationInCaptureWorker(uint64_t id, int64_t browser_id, const std::string& origin) {
  std::lock_guard<std::mutex> hold(lock());
  ExternalCapture& s = state();
  if (ShuttingDown() || !s.client || !s.client->pid()) return false;
  // The consent never leaves this lock: minted for this tab and origin, sent once.
  return s.client->OpenLocation(id, s.client->Mint("location", "location", browser_id, origin));
}

bool CloseLocationInCaptureWorker(const std::string& origin) {
  std::lock_guard<std::mutex> hold(lock());
  ExternalCapture& s = state();
  return !ShuttingDown() && s.client && s.client->pid() && s.client->CloseLocation(origin);
}

void InstallExternalCapture() {
  if (Supported()) fork_api().set_external_capture_handler(&Handler(), nullptr);
}

void ForgetCaptures() {
  // The fork keeps the handler installed through CefShutdown (it ignores a change after
  // CefInitialize), so the shim's own flag makes the handler a no-op from here, and no capture
  // call reaches the fork again.
  g_shutting_down.store(true, std::memory_order_release);
  std::set<uint64_t> devices;
  std::unique_ptr<cmux_capture::Client> client;
  LineSink sink;
  {
    std::lock_guard<std::mutex> hold(lock());
    ++state().generation;
    client = DetachClient(&devices);
    sink = std::exchange(state().sink, LineSink());
  }
  // Chromium stops its devices itself at shutdown; the worker sees its channel close and exits.
  // Destroying the client joins its threads, so no frame reaches the fork after this.
  client.reset();
  // UI thread (cmux_shim_shutdown), with the client's threads joined: no line of it follows.
  ReleaseSink(sink);
}

}  // namespace cmux_shim

using namespace cmux_shim;

extern "C" {

int cmux_shim_capture_supported(void) {
  return Supported() ? 1 : 0;
}

int cmux_shim_capture_prepare(cmux_shim_capture_line_fn on_line, void* context) {
  if (!Supported() || ShuttingDown() || !on_line) return -1;
  // The new worker's generation; the running one keeps its own until the new one replaces it
  // below (a failed prepare changes nothing). Only the UI thread changes it.
  uint64_t generation;
  {
    std::lock_guard<std::mutex> hold(lock());
    generation = state().generation + 1;
  }
  cmux_capture::Client::Delegate delegate;
  delegate.frame = [](IOSurfaceRef surface, const cmux_capture::FrameInfo& info) {
    // The fork retains the surface and takes its own use count while Chromium reads it; a frame of
    // a stopped device is refused there.
    if (ShuttingDown()) return;
    fork_api().external_capture_frame(info.stream, surface, info.x, info.y, info.width, info.height, info.scale,
                                      info.timestamp_us);
  };
  // Pages' microphones (shim_devices.mm): each quantum, and silence for a gap, straight to the device; the fork
  // copies it and refuses a stopped device or a wrong format.
  if (DevicesInHelper()) {
    delegate.audio = [](const float* samples, const cmux_capture::AudioInfo& info) {
      if (ShuttingDown() || !fork_api().external_audio_data) return;
      if (fork_api().external_audio_data(info.stream, samples, static_cast<int>(info.frames),
                                         static_cast<int>(info.channels), static_cast<int>(info.rate),
                                         info.timestamp_us)) {
        return;
      }
      RefuseAudio(info.stream);
    };
  }
  delegate.line = [generation](const std::string& line) {
    CefPostTask(TID_UI, base::BindOnce(&HandleLine, generation, line));
  };
  delegate.gone = [generation] { CefPostTask(TID_UI, base::BindOnce(&WorkerGone, generation)); };
  std::string error;
  std::unique_ptr<cmux_capture::Client> client = cmux_capture::Client::Prepare(std::move(delegate), &error);
  if (!client) {
    NSLog(@"cmux page capture: no worker channel: %s", error.c_str());
    return -1;
  }
  const int fd = client->child_fd();
  std::set<uint64_t> devices;
  std::unique_ptr<cmux_capture::Client> replaced;
  LineSink released;
  {
    std::lock_guard<std::mutex> hold(lock());
    replaced = DetachClient(&devices);
    state().generation = generation;
    state().client = std::move(client);
    released = std::exchange(state().sink, LineSink{on_line, context});
  }
  EndDevices(devices, "the capture helper was replaced");
  // Joins the old client's threads, so nothing of its generation is posted after this; what was
  // posted before is dropped (its generation is gone) and never reads the old sink. Its NULL line
  // follows on a later UI turn, not inside the host's call.
  const bool had_worker = replaced != nullptr;
  replaced.reset();
  // Pages' location sessions ended with the old worker.
  if (had_worker) LocationWorkerGone();
  if (released.on_line) CefPostTask(TID_UI, base::BindOnce(&ReleaseSink, released));
  return fd;
}

int cmux_shim_capture_attach(int pid) {
  std::lock_guard<std::mutex> hold(lock());
  ExternalCapture& s = state();
  if (!s.client || s.client->pid() != 0) return 0;
  std::string error;
  if (!s.client->Attach(static_cast<pid_t>(pid), &error)) {
    NSLog(@"cmux page capture: %s", error.c_str());
    return 0;
  }
  return 1;
}

int cmux_shim_capture_ask(int what, int request) {
  std::lock_guard<std::mutex> hold(lock());
  ExternalCapture& s = state();
  if (!s.client || !s.client->pid()) return 0;
  switch (what) {
    case 1: return s.client->Send("{\"permissions\":{}}") ? 1 : 0;
    case 2: return s.client->Send("{\"request_permission\":{\"kind\":\"screen\"}}") ? 1 : 0;
    case 3: return s.client->Send("{\"sources\":{\"id\":" + std::to_string(request) + "}}") ? 1 : 0;
    default: return 0;
  }
}

int cmux_shim_display_capture_allow(int prompt_token, const char* source, const char* label) {
  const std::string picked = source ? source : "";
  const std::string kind = cmux_capture::SourceKind(picked);
  int browser_id = 0;
  std::string origin;
  if (kind.empty() || !Supported() || ShuttingDown() || !PeekDisplayCapture(prompt_token, &browser_id, &origin)) return 0;
  cmux_capture::Consent consent;
  {
    std::lock_guard<std::mutex> hold(lock());
    ExternalCapture& s = state();
    if (!s.client || !s.client->pid()) return 0;
    consent = s.client->Mint(kind, picked, browser_id, origin);
    // A consent whose device never started (the page went away) is dropped once it expired.
    const uint64_t now_ms = consent.not_after_ms - cmux_capture::kConsentLifetimeMs;
    for (auto it = s.consents.begin(); it != s.consents.end();) {
      it = it->second.not_after_ms < now_ms ? s.consents.erase(it) : std::next(it);
    }
    s.consents[consent.grant] = consent;
  }
  const int surface = kind == "display" ? 1 : 2;
  const std::string track_label = TrackLabel(label);
  if (!fork_api().browser_set_display_capture_source(browser_id, surface, consent.grant.c_str(), track_label.c_str())) {
    std::lock_guard<std::mutex> hold(lock());
    state().consents.erase(consent.grant);
    return 0;
  }
  // Video only: system audio would be captured by Chromium in cmux's own process.
  return ContinueDisplayCapture(prompt_token, kMediaDesktopVideoCapture) ? 1 : 0;
}

void cmux_shim_browser_stop_capture(int browser_id, int kinds) {
  // 1 the screen, 2 the camera, 4 the microphone (cef_cmux.h's kinds).
  kinds &= 1 | 2 | 4;
  if (kinds && Supported() && !ShuttingDown() && fork_api().browser_stop_capture) {
    fork_api().browser_stop_capture(browser_id, kinds);
  }
}

}  // extern "C"
