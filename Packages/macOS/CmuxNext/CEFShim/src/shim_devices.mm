// Pages' cameras and microphones in the Screen Sharing helper (plans/cmux-next/browser-permissions-shared-helper.md
// §7.3, §7.4; the slice 3 contract). Chromium runs in cmux's process, so a camera or microphone it opens itself is
// charged to cmux: macOS asks for cmux's Camera and Microphone access. With a fork that has the external device
// handler (include/cef_cmux.h, API 42) and a host whose build has the helper (cmux_shim_capture_use_helper_devices),
// Chromium still lists the devices but opens none: every camera launch and every microphone input stream a page
// starts is a device of the fork's that this file feeds from the helper's worker
// (cmux-tui/crates/cmux-rd-host/src/browser_capture.rs), which opens the device under the helper's own grant.
//
// A page gets a device only after the person allowed it (or cmux's site store answered for them):
// cmux_shim_permission_continue records that tab's allowance, with the kinds allowed and the main frame's origin then,
// and starts nothing. Each device Chromium opens for that tab starts in the worker under a single-use consent for
// (kind, "<kind>:<Chromium's device id>", the tab, that origin); without an allowance for its kind it fails
// (NotReadableError). The allowance ends when the main frame loads another origin (a same-origin navigation keeps it,
// as Chromium's one-time grant does), the renderer crashes, the tab closes, or cmux shuts down.
//
// Threads: the fork calls start and stop on a Chromium device thread, which must never block or wait on the UI
// thread: the allowance is read under `lock()` and every failure goes to Chromium on a later UI turn. The rest runs on
// the UI thread. Frames and audio reach the fork from the capture client's threads (shim_capture.mm).

#include <algorithm>
#include <atomic>
#include <cmath>
#include <map>
#include <mutex>
#include <string>

#include "capture_client.h"
#include "include/cef_parser.h"
#include "permission_prompt_policy.h"
#include "shim_internal.h"

namespace cmux_shim {

namespace {

// The fork's API version with the external device handler (CMUX-API.md).
constexpr int kExternalDeviceApi = 42;

// cmux_external_device_handler_t's kinds.
constexpr int kCameraKind = 3;
constexpr int kMicrophoneKind = 4;

// An allowance's kinds.
constexpr uint32_t kAllowCamera = 1;
constexpr uint32_t kAllowMicrophone = 2;

// The fork names a device in at most 256 bytes of UTF-8.
constexpr size_t kMaxDeviceIdBytes = 256;

// What cmux allowed a tab's page: its kinds, and the main frame's origin when it allowed them.
struct Allowance {
  uint32_t kinds = 0;
  std::string origin;
};

struct PageDevices {
  // The host asked for the helper's devices before CefInitialize (and the fork has the API).
  std::atomic<bool> requested{false};
  // CefInitialize came: the fork read its handler (or Chromium's own capture) for good.
  std::atomic<bool> started{false};
  // ForgetDevices ran: no device starts any more.
  std::atomic<bool> forgotten{false};
  // Allowances by browser, under lock().
  std::map<int, Allowance> allowances;
};

PageDevices& state() {
  static auto* value = new PageDevices();
  return *value;
}

std::mutex& lock() {
  static auto* mutex = new std::mutex();
  return *mutex;
}

bool Supported() {
  const ForkApi& api = fork_api();
  return api.version >= kExternalDeviceApi && api.set_external_device_handler && api.external_audio_data &&
         CaptureSupported();
}

bool Live() {
  return state().requested && !state().forgotten && !CaptureShuttingDown();
}

// The origin of `url` as Chromium has it ("https://meet.example.com/"); "" for a URL without one (about:, data:).
std::string OriginOf(const std::string& url) {
  CefURLParts parts;
  if (!CefParseURL(url, parts)) return std::string();
  return CefString(&parts.origin).ToString();
}

// Chromium's id of a device, as the worker takes it in a source: 1 to 256 bytes, no control characters (the consent's
// message is newline-separated).
bool DeviceIdIsTaken(const std::string& id) {
  if (id.empty() || id.size() > kMaxDeviceIdBytes) return false;
  for (unsigned char c : id) {
    if (c < 0x20 || c == 0x7f) return false;
  }
  return true;
}

// A Chromium device thread: a camera or microphone a page opened.
void StartDevice(void*, uint64_t device, int browser_id, int kind, const char* device_id, int width, int height,
                 double frame_rate, int sample_rate, int channels) {
  // Shutdown began: the device fails while the fork still takes calls (a microphone's getUserMedia() waits for an
  // answer), and is never fed.
  if (!Live()) return FailCaptureDevice(device, "cmux is quitting");
  const char* name = kind == kCameraKind ? "camera" : kind == kMicrophoneKind ? "microphone" : nullptr;
  if (!name) return FailCaptureDevice(device, "the helper opens only cameras and microphones");
  const uint32_t bit = kind == kCameraKind ? kAllowCamera : kAllowMicrophone;
  // A start the fork could not tie to a tab (browser 0) has no allowance: it fails closed.
  std::string origin;
  bool allowed = false;
  {
    std::lock_guard<std::mutex> hold(lock());
    auto found = state().allowances.find(browser_id);
    if (browser_id > 0 && found != state().allowances.end() && (found->second.kinds & bit)) {
      allowed = true;
      origin = found->second.origin;
    }
  }
  if (!allowed) return FailCaptureDevice(device, "no consent for this capture");
  const std::string id = device_id ? device_id : "";
  if (!DeviceIdIsTaken(id)) return FailCaptureDevice(device, "the device's id is not one the helper takes");
  cmux_capture::StartOptions options;
  if (kind == kCameraKind) {
    // The page's requested format is an upper bound; the worker keeps the camera's own rate below it.
    options.fps = frame_rate >= 1 ? std::min(60, static_cast<int>(std::lround(frame_rate))) : 30;
    options.max_width = std::max(width, 0);
    options.max_height = std::max(height, 0);
  } else {
    // The stream's parameters, which the worker must deliver (the fork refuses audio in another format).
    if (sample_rate < 8000 || sample_rate > 192000 || channels < 1 || channels > 2) {
      return FailCaptureDevice(device, "the helper records 1 or 2 channels at 8 to 192 kHz");
    }
    options.rate = sample_rate;
    options.channels = channels;
  }
  bool not_running = false;
  std::string reason;
  if (StartMediaInCaptureWorker(device, name, id, browser_id, origin, options, &not_running, &reason)) return;
  FailCaptureDevice(device, reason);
  // The worker ended since the person allowed the page: the bar says so (and the host starts one for the next try).
  if (not_running) TellHostDeviceOff(browser_id, name, origin, "not_running");
}

void StopDevice(void*, uint64_t device) {
  if (CaptureShuttingDown()) return;
  StopCaptureDevice(device);
}

const ForkExternalDeviceHandler& Handler() {
  static const ForkExternalDeviceHandler handler = {&StartDevice, &StopDevice};
  return handler;
}

}  // namespace

bool DevicesInHelper() {
  return state().requested;
}

void InstallExternalDevices() {
  state().started = true;
  if (state().requested) fork_api().set_external_device_handler(&Handler(), nullptr);
}

bool AllowPageDevices(int browser_id, uint32_t requested) {
  uint32_t kinds = 0;
  if (requested & (kPermissionCamera | kPermissionCameraPanTiltZoom)) kinds |= kAllowCamera;
  if (requested & kPermissionMicrophone) kinds |= kAllowMicrophone;
  if (!kinds || !Live()) return false;
  // The page that asked is the one showing: Chromium dismisses a prompt whose page went away.
  CefRefPtr<CefBrowser> browser = BrowserById(browser_id);
  CefRefPtr<CefFrame> frame = browser ? browser->GetMainFrame() : nullptr;
  const std::string origin = frame ? OriginOf(frame->GetURL().ToString()) : std::string();
  // A page with no origin of its own gets no device (fail closed).
  if (origin.empty()) return false;
  std::lock_guard<std::mutex> hold(lock());
  Allowance& allowance = state().allowances[browser_id];
  if (allowance.origin != origin) allowance = Allowance{0, origin};
  allowance.kinds |= kinds;
  return true;
}

void PageDevicesNavigated(int browser_id, const std::string& url) {
  if (!state().requested) return;
  const std::string origin = OriginOf(url);
  std::lock_guard<std::mutex> hold(lock());
  auto found = state().allowances.find(browser_id);
  if (found != state().allowances.end() && (origin.empty() || found->second.origin != origin)) {
    state().allowances.erase(found);
  }
}

void ForgetPageDevices(int browser_id) {
  std::lock_guard<std::mutex> hold(lock());
  state().allowances.erase(browser_id);
}

void ForgetDevices() {
  // The fork keeps its handler through CefShutdown; from here every start fails or is ignored.
  state().forgotten = true;
  std::lock_guard<std::mutex> hold(lock());
  state().allowances.clear();
}

}  // namespace cmux_shim

using namespace cmux_shim;

extern "C" {

int cmux_shim_capture_use_helper_devices(void) {
  // Only before Chromium starts: the fork reads its handler then.
  if (!Supported() || state().started || CaptureShuttingDown()) return 0;
  state().requested = true;
  return 1;
}

}  // extern "C"
