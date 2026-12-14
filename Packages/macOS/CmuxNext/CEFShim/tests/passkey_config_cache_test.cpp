// Checks the passkey-configuration cache (CEFShim/src/passkey_config_cache.h): a probe that never
// returns (a wedged AuthenticationServicesAgent) costs a read at most one bounded wait, later reads
// none, and a working probe's answer is what Chromium gets (scripts/cmux-next/test-passkey-config-cache-cpp.sh).
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <iostream>
#include <mutex>
#include <thread>

#include "../src/passkey_config_cache.h"

using cmux_shim::PasskeyConfigCache;
using std::chrono::milliseconds;
using Clock = std::chrono::steady_clock;

static int g_cases = 0;
static int g_failures = 0;

static void Expect(bool ok, const char* what) {
  ++g_cases;
  if (!ok) {
    ++g_failures;
    std::cerr << "FAIL " << what << "\n";
  }
}

static void SpawnThread(std::function<void()> work) {
  std::thread(std::move(work)).detach();
}

// A probe that blocks until released, like the XPC call to a wedged agent.
struct Gate {
  std::mutex mutex;
  std::condition_variable cv;
  bool open = false;
  std::atomic<int> calls{0};
  void Wait() {
    ++calls;
    std::unique_lock<std::mutex> lock(mutex);
    cv.wait(lock, [this] { return open; });
  }
  void Open() {
    std::lock_guard<std::mutex> lock(mutex);
    open = true;
    cv.notify_all();
  }
};

static long MsSince(Clock::time_point start) {
  return static_cast<long>(std::chrono::duration_cast<milliseconds>(Clock::now() - start).count());
}

static void WedgedProbeNeverHangsAReader() {
  auto gate = std::make_shared<Gate>();
  PasskeyConfigCache cache([gate] { gate->Wait(); return true; }, [] { return true; }, SpawnThread,
                           milliseconds(200), milliseconds(60000));
  cache.Start();
  auto start = Clock::now();
  bool first = cache.Answer();
  long first_ms = MsSince(start);
  Expect(first, "wedged: the first read gets the fallback (iCloud account: yes)");
  Expect(first_ms >= 150 && first_ms < 1500, "wedged: the first read waits about first_wait, not forever");
  start = Clock::now();
  for (int i = 0; i < 100; ++i) cache.Answer();
  Expect(MsSince(start) < 100, "wedged: later reads do not wait");
  Expect(cache.ProbesStarted() == 1, "wedged: one probe in flight, never a pile of parked threads");
  Expect(cache.Cached() == -1, "wedged: no answer is invented");
  gate->Open();
}

static void FallbackFollowsTheOldCheck() {
  auto gate = std::make_shared<Gate>();
  PasskeyConfigCache cache([gate] { gate->Wait(); return true; }, [] { return false; }, SpawnThread,
                           milliseconds(50), milliseconds(60000));
  cache.Start();
  Expect(!cache.Answer(), "wedged: no iCloud account means no iCloud Keychain");
  gate->Open();
}

static void WorkingProbeIsTheAnswer() {
  std::atomic<int> calls{0};
  PasskeyConfigCache cache(
      [&calls] {
        ++calls;
        std::this_thread::sleep_for(milliseconds(20));
        return true;
      },
      [] { return false; }, SpawnThread, milliseconds(1000), milliseconds(60000));
  cache.Start();
  Expect(cache.Answer(), "configured Mac: the first read waits for the probe and says yes");
  Expect(cache.Cached() == 1, "configured Mac: the answer is cached");
  for (int i = 0; i < 50; ++i) cache.Answer();
  Expect(calls.load() == 1, "configured Mac: fresh reads do not call Apple again");
}

static void NotConfiguredIsNo() {
  PasskeyConfigCache cache([] { return false; }, [] { return true; }, SpawnThread, milliseconds(1000),
                           milliseconds(60000));
  cache.Start();
  Expect(!cache.Answer(), "unconfigured Mac: the probe's no wins over the fallback's yes");
}

static void ReadWithoutStartStartsTheProbe() {
  PasskeyConfigCache cache([] { return true; }, [] { return false; }, SpawnThread, milliseconds(1000),
                           milliseconds(60000));
  Expect(cache.Answer(), "a read before Start still gets the probe's answer");
}

static void StaleAnswerRefreshesInTheBackground() {
  std::atomic<int> calls{0};
  std::atomic<bool> configured{false};
  PasskeyConfigCache cache(
      [&] {
        ++calls;
        return configured.load();
      },
      [] { return false; }, SpawnThread, milliseconds(1000), milliseconds(30));
  cache.Start();
  Expect(!cache.Answer(), "refresh: first answer no");
  configured = true;  // the person turns on iCloud Keychain
  std::this_thread::sleep_for(milliseconds(60));
  Expect(!cache.Answer(), "refresh: a stale read returns the old answer at once and starts a refresh");
  auto start = Clock::now();
  while (cache.Cached() != 1 && MsSince(start) < 2000) std::this_thread::sleep_for(milliseconds(5));
  Expect(cache.Answer(), "refresh: the next read has the new answer");
  Expect(calls.load() == 2, "refresh: exactly one refresh probe");
}

static void ProbeAnswerAfterTimeoutIsUsed() {
  auto gate = std::make_shared<Gate>();
  PasskeyConfigCache cache([gate] { gate->Wait(); return true; }, [] { return false; }, SpawnThread,
                           milliseconds(20), milliseconds(60000));
  cache.Start();
  Expect(!cache.Answer(), "slow agent: the fallback while the probe runs");
  gate->Open();
  auto start = Clock::now();
  while (cache.Cached() != 1 && MsSince(start) < 2000) std::this_thread::sleep_for(milliseconds(5));
  Expect(cache.Answer(), "slow agent: Apple's answer once it arrives");
  Expect(cache.ProbesStarted() == 1, "slow agent: reads while it ran started no second probe");
}

int main() {
  WedgedProbeNeverHangsAReader();
  FallbackFollowsTheOldCheck();
  WorkingProbeIsTheAnswer();
  NotConfiguredIsNo();
  ReadWithoutStartStartsTheProbe();
  StaleAnswerRefreshesInTheBackground();
  ProbeAnswerAfterTimeoutIsUsed();
  std::cout << g_cases << " cases, " << g_failures << " failures\n";
  return g_failures == 0 ? 0 : 1;
}
