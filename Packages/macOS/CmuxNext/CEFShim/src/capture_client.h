// The app's side of page capture in the Screen Sharing helper
// (plans/cmux-next/browser-permissions-shared-helper.md): the channel to one
// `cmux-screen-sharing __browser-capture` worker
// (cmux-tui/crates/cmux-rd-host/src/browser_capture.rs) and its frame port.
// No CEF here, so the worker's own test drives this exact code against the real
// worker (cmux-rd-host tests/browser_capture_app_client.rs); shim_capture.mm
// joins it to Chromium.
//
// - Control: one end of a socket pair, JSON lines. The worker gets the other
//   end as its stdin and stdout, and checks with the kernel that this process
//   started it.
// - Frames: Mach messages to a receive right this process checked in under a
//   random bootstrap name (named in hello). Each carries an IOSurface send right;
//   a message is taken only when its audit trailer names the worker's pid,
//   pinned to the pid version of the worker's hello message. Queue limit 1, and
//   a use count on each surface while it is handed on (the worker's contract,
//   src/mac/frame_port.rs). Camera frames come the same way.
// - Microphone audio: Mach messages to a second receive right (named in hello
//   as "audio", only when the caller takes audio), one 10 ms quantum of
//   interleaved float32 samples inline each, taken under the same audit-trailer
//   rule. Queue limit 20 (200 ms); the worker drops a quantum when it is full,
//   and this side fills the sequence gap with silence, so timing holds.
// - Consent: a fresh 32-byte key per worker, given in hello. Each capture start
//   and each page's location session carries HMAC-SHA256(key, "cmux-capture-v1\n
//   {kind}\n{source}\n{grant}\n{browser}\n{origin}\n{not_after_ms}"), minted
//   here only for what the person allowed, valid for 60 s and once.
// - Location (src/browser_location.rs): a site's session opens with the consent of the
//   person's Allow (kind and source "location"); the worker runs CoreLocation while one is open.
// - Camera and microphone: a start with kind "camera" or "microphone" and source
//   "camera:<device id>" or "microphone:<device id>" (Chromium's own id of the
//   device), one consent per device start.
#pragma once

#include <IOSurface/IOSurfaceRef.h>
#include <sys/types.h>

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>

namespace cmux_capture {

// `CmuxCaptureFrame` (src/mac/frame_port.rs) besides its surface.
struct FrameInfo {
  uint64_t stream = 0;
  uint64_t sequence = 0;
  int64_t timestamp_us = 0;  // CLOCK_UPTIME_RAW (mach_absolute_time) in microseconds
  double x = 0, y = 0, width = 0, height = 0;  // content rect, surface pixels
  double scale = 1;                            // surface pixels per point
};

// One microphone quantum (the worker's audio message, 'caud') besides its samples.
struct AudioInfo {
  uint64_t stream = 0;
  uint64_t sequence = 0;
  uint32_t frames = 0;    // per channel
  uint32_t channels = 0;  // interleaved
  uint32_t rate = 0;      // frames per second
  int64_t timestamp_us = 0;  // capture time of the first frame, CLOCK_UPTIME_RAW in microseconds
};

// One minted consent: what a `start` line carries.
struct Consent {
  std::string kind;    // "display", "window", "location", "camera" or "microphone"
  std::string source;  // "display:<id>", "window:<id>", "location", "camera:<id>", "microphone:<id>"
  std::string grant;   // 32 lowercase hex digits, single use
  int64_t browser = 0;
  std::string origin;
  uint64_t not_after_ms = 0;  // wall clock, ms since 1970
  std::string token;          // 64 lowercase hex digits
};

// How long a minted consent lives: the worker refuses longer (MAX_LIFETIME_MS).
constexpr uint64_t kConsentLifetimeMs = 60000;

// What a `start` asks besides its consent; a zero is left out of the line.
struct StartOptions {
  int fps = 0;         // display, window, camera: frames per second
  int max_width = 0;   // display, window, camera
  int max_height = 0;  // camera: the page's requested size is an upper bound
  int rate = 0;        // microphone: the stream's sample rate, which the worker must deliver
  int channels = 0;    // microphone: 1 or 2
};

// The message a consent's token signs (the worker's Consent::message).
std::string ConsentMessage(const Consent& consent);
// `text` as a JSON string literal.
std::string JsonString(const std::string& text);
// A capture source id the worker lists: "display:<digits>" or "window:<digits>". The kind it
// names ("display" or "window"), or "" for anything else.
std::string SourceKind(const std::string& source);

class Client {
 public:
  struct Delegate {
    // The frame thread: a frame of `info.stream`. The surface is retained and in use for the call
    // only; a consumer that keeps it takes its own reference and use count.
    std::function<void(IOSurfaceRef surface, const FrameInfo& info)> frame;
    // The control thread: one line from the worker, without its newline.
    std::function<void(const std::string& line)> line;
    // The control thread: the worker's channel closed (it exited, or refused this process).
    std::function<void()> gone;
    // The audio thread: `info.frames` frames of `info.channels` interleaved float32 samples of microphone
    // `info.stream` (valid for the call only). A gap in a stream's sequence comes first as silence, one call per
    // missing quantum. Set it to take audio: Prepare then checks in the audio port and hello names it.
    std::function<void(const float* samples, const AudioInfo& info)> audio;
  };

  // The channel and frame port for a worker the caller starts next, on child_fd(). Null, with
  // `error` set, when either cannot be made.
  static std::unique_ptr<Client> Prepare(Delegate delegate, std::string* error);
  // Closes the channel (the worker sees EOF and exits), ends both threads and destroys the port.
  // Never on a delegate thread.
  ~Client();
  Client(const Client&) = delete;
  Client& operator=(const Client&) = delete;

  // The worker's end, its stdin and stdout; -1 after Attach.
  int child_fd() const { return child_fd_; }
  // The worker was started as `pid` on child_fd(): closes this process's copy of that end,
  // starts both threads and says hello. False (with `error`) when it could not.
  bool Attach(pid_t pid, std::string* error);
  pid_t pid() const { return pid_; }

  // A consent for one capture of `source` (of `kind`, "display", "window", "camera" or
  // "microphone") the person allowed `origin` in `browser`, or for its location session (both
  // "location"): a fresh grant, valid kConsentLifetimeMs.
  Consent Mint(const std::string& kind, const std::string& source, int64_t browser, const std::string& origin) const;
  // Writes one line (a JSON object; the newline is added). False when the channel is closed.
  bool Send(const std::string& line);
  // {"start":...} for `consent` as stream `id`.
  bool Start(uint64_t id, const Consent& consent, const StartOptions& options);
  bool Start(uint64_t id, const Consent& consent, int fps, int max_width);
  bool Stop(uint64_t id);
  // {"location_open":...}: the location session of `consent.origin`, the site the person allowed in
  // `consent.browser`, as request `id` (location_sessions.h keeps them). The worker answers
  // {"location":{"status":..,"services":..}}, or {"location_refused":{"id":..,"browser":..}}.
  bool OpenLocation(uint64_t id, const Consent& consent);
  // Ends `origin`'s session; the worker stops CoreLocation with the last one.
  bool CloseLocation(const std::string& origin);
  // Chromium watches (best accuracy when `high_accuracy`), or stops watching. Positions come as
  // {"position":{...}}, failures as {"location_error":{"code":..,"message":..}}.
  bool WatchLocation(bool high_accuracy);
  bool UnwatchLocation();
  // macOS's location prompt for the helper (only while it never asked; only with a session open).
  bool RequestLocationPermission();

 private:
  Client() = default;
  void ReadLines();
  void ReceiveFrames();
  void ReceiveAudio();
  // The worker's pid version, from the first hello it sent to either port: 0 until then, else
  // (1 << 32) | version. Both receivers take only messages of that version.
  bool PinWorkerVersion(uint32_t version);
  bool IsWorkerVersion(uint32_t version) const;

  Delegate delegate_;
  int fd_ = -1;        // this process's end of the control socket pair
  int child_fd_ = -1;  // the worker's end, until Attach
  pid_t pid_ = 0;
  unsigned char key_[32] = {};
  std::string port_name_;
  uint32_t port_ = 0;  // mach_port_t: the receive right of the frame port
  std::string audio_name_;
  uint32_t audio_port_ = 0;  // mach_port_t: the receive right of the audio port, when audio is taken
  std::atomic<uint64_t> pinned_{0};
  std::mutex write_lock_;
  std::thread reader_;
  std::thread receiver_;
  std::thread audio_receiver_;
  std::atomic<bool> closing_{false};
};

}  // namespace cmux_capture
