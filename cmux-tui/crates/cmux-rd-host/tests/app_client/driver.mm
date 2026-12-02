// The cmux app's capture client (Packages/macOS/CmuxNext/CEFShim/src/capture_client.mm, the code
// the CEF shim runs) against the real `cmux-rd __browser-capture` worker: this program plays the
// app as the shim does (it starts the worker on the client's descriptor and plays Chromium's
// device with the frames). tests/browser_capture_app_client.rs compiles and runs it.
//
// Usage: driver <path to cmux-rd>. Prints one line per check; exits 0 when every check passed.
// The worker runs with the synthetic location (CMUX_RD_SYNTHETIC_LOCATION=1, bench builds) in
// place of CoreLocation, which needs a Location Services grant no test runner holds.

#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#include "capture_client.h"

extern char** environ;

namespace {

// The stream id of the person's capture (Chromium's device id in the app).
constexpr uint64_t kStream = 7;
std::mutex mutex;
std::condition_variable changed;
std::vector<std::string> lines;
bool gone = false;
uint64_t frames = 0;
uint64_t last_sequence = 0;
bool in_order = true;
size_t frame_width = 0;
uint64_t frames_of_other_streams = 0;
int failures = 0;

void Check(bool ok, const std::string& what) {
  printf("%s %s\n", ok ? "ok" : "FAIL", what.c_str());
  fflush(stdout);
  if (!ok) failures++;
}

// The first line containing `needle` that arrives within 20 s (the worker answers in
// milliseconds; the deadline only keeps a broken worker from hanging the test).
std::string WaitLine(const std::string& needle) {
  std::unique_lock<std::mutex> hold(mutex);
  std::string found;
  changed.wait_for(hold, std::chrono::seconds(20), [&] {
    for (size_t i = 0; i < lines.size(); i++) {
      if (lines[i].find(needle) != std::string::npos) {
        found = lines[i];
        lines.erase(lines.begin() + static_cast<long>(i));
        return true;
      }
    }
    return gone;
  });
  return found;
}

// Waits until `count` frames of the person's stream arrived, within 20 s.
bool WaitFrames(uint64_t count) {
  std::unique_lock<std::mutex> hold(mutex);
  return changed.wait_for(hold, std::chrono::seconds(20), [&] { return frames >= count || gone; }) &&
         frames >= count;
}

}  // namespace

int main(int argc, char** argv) {
  if (argc != 2) {
    fprintf(stderr, "usage: driver <cmux-rd>\n");
    return 2;
  }
  cmux_capture::Client::Delegate delegate;
  delegate.frame = [](IOSurfaceRef surface, const cmux_capture::FrameInfo& info) {
    std::lock_guard<std::mutex> hold(mutex);
    if (info.stream != kStream) {
      frames_of_other_streams++;
    } else {
      if (info.sequence <= last_sequence) in_order = false;
      last_sequence = info.sequence;
      frame_width = IOSurfaceGetWidth(surface);
      frames++;
    }
    changed.notify_all();
  };
  delegate.line = [](const std::string& line) {
    std::lock_guard<std::mutex> hold(mutex);
    lines.push_back(line);
    changed.notify_all();
  };
  delegate.gone = [] {
    std::lock_guard<std::mutex> hold(mutex);
    gone = true;
    changed.notify_all();
  };
  setenv("CMUX_RD_SYNTHETIC_LOCATION", "1", 1);
  std::string error;
  std::unique_ptr<cmux_capture::Client> client = cmux_capture::Client::Prepare(std::move(delegate), &error);
  if (!client) {
    fprintf(stderr, "prepare: %s\n", error.c_str());
    return 1;
  }

  // As SignedHelperLaunch.spawn: the worker's stdin and stdout are the client's descriptor.
  posix_spawn_file_actions_t actions;
  posix_spawn_file_actions_init(&actions);
  posix_spawn_file_actions_adddup2(&actions, client->child_fd(), STDIN_FILENO);
  posix_spawn_file_actions_adddup2(&actions, client->child_fd(), STDOUT_FILENO);
  char mode[] = "__browser-capture";
  char* args[] = {argv[1], mode, nullptr};
  pid_t pid = 0;
  int spawned = posix_spawn(&pid, argv[1], &actions, nullptr, args, environ);
  posix_spawn_file_actions_destroy(&actions);
  if (spawned != 0) {
    fprintf(stderr, "spawn: %s\n", strerror(spawned));
    return 1;
  }
  Check(client->Attach(pid, &error), "attach and hello");
  Check(WaitLine("\"ready\"").find("\"pid\":" + std::to_string(pid)) != std::string::npos,
        "the worker is ready and names its pid");

  // A token the app did not sign is refused.
  cmux_capture::Consent forged = client->Mint("display", "synthetic", 3, "https://example.com");
  forged.token[0] = forged.token[0] == '0' ? '1' : '0';
  client->Start(1, forged, 30, 640);
  Check(WaitLine("\"error\"").find("consent_refused") != std::string::npos, "a forged consent is refused");

  // A consent minted for one origin does not start a capture for another.
  cmux_capture::Consent other = client->Mint("display", "synthetic", 3, "https://example.com");
  other.origin = "https://evil.example";
  client->Start(2, other, 30, 640);
  Check(WaitLine("\"error\"").find("consent_refused") != std::string::npos,
        "a consent does not carry over to another origin");

  // The person's capture: started, then frames as IOSurfaces from the worker, in order.
  cmux_capture::Consent consent = client->Mint("display", "synthetic", 3, "https://example.com");
  client->Start(kStream, consent, 30, 640);
  Check(WaitLine("\"started\"").find("\"id\":7") != std::string::npos, "the consented capture starts");
  Check(WaitFrames(5), "five frames arrive on the frame port");
  {
    std::lock_guard<std::mutex> hold(mutex);
    Check(in_order, "frame sequences only grow");
    Check(frame_width == 640, "each frame is the worker's 640-wide surface");
    Check(frames_of_other_streams == 0, "no frame of a refused start");
  }

  // The same consent again: single use.
  client->Start(8, consent, 30, 640);
  Check(WaitLine("\"error\"").find("consent_refused") != std::string::npos, "a used consent is refused");

  client->Stop(kStream);
  Check(WaitLine("\"stopped\"").find("\"id\":7") != std::string::npos, "stop ends the capture");

  // Location: Chromium's watch with no page the person allowed is denied.
  client->WatchLocation(true);
  Check(WaitLine("\"location_error\"").find("\"code\":1") != std::string::npos,
        "no position without a page's location session");
  // A location consent never starts a screen capture.
  cmux_capture::Consent place = client->Mint("location", "location", 3, "https://maps.example");
  client->Start(9, place, 30, 640);
  Check(WaitLine("\"error\"").find("bad_request") != std::string::npos, "a location consent starts no capture");
  // The person allowed the page: its session opens with the helper's status, and positions follow.
  client->OpenLocation(10, client->Mint("location", "location", 3, "https://maps.example"));
  Check(WaitLine("\"location\"").find("\"status\":2") != std::string::npos,
        "the page's session opens with the helper's status");
  client->WatchLocation(true);
  const std::string fix = WaitLine("\"position\"");
  Check(fix.find("\"latitude\":59.3293") != std::string::npos && fix.find("\"accuracy\":5.0") != std::string::npos,
        "a high-accuracy watch gets the helper's position");
  client->UnwatchLocation();
  // A consent for another tab does not open this one's, and a used one never again.
  cmux_capture::Consent other_tab = client->Mint("location", "location", 3, "https://maps.example");
  other_tab.browser = 4;
  client->OpenLocation(11, other_tab);
  Check(WaitLine("\"location_refused\"").find("\"id\":11") != std::string::npos,
        "a location consent does not carry over to another tab");
  client->CloseLocation(3);
  client->WatchLocation(false);
  Check(WaitLine("\"location_error\"").find("\"code\":1") != std::string::npos,
        "the last page's close ends positions");

  // The app closes the channel: the worker exits cleanly.
  client.reset();
  int status = 0;
  while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {
  }
  Check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "the worker exits when the app's channel closes");
  printf("%s\n", failures == 0 ? "PASS" : "FAILED");
  return failures == 0 ? 0 : 1;
}
