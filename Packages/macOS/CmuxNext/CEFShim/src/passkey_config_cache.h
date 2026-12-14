// "Is this Mac set up for passkeys?" without the caller ever waiting on Apple's answer past a bound.
//
// Chromium (macOS 26.2+, feature WebAuthnICloudKeychainUseDeviceConfiguredForPasskeys) reads
// +[ASAuthorizationWebBrowserPublicKeyCredentialManager isDeviceConfiguredForPasskeys] on the UI
// thread, which is the app's main thread: once during CefInitialize (to pick the default of the
// "create passkeys in iCloud Keychain" pref), then on every WebAuthn request and on
// isUserVerifyingPlatformAuthenticatorAvailable. That property is a synchronous XPC call to the
// user's AuthenticationServicesAgent; when the agent is wedged it never returns and the app hangs in
// cef_initialize forever (cmux#83085). shim_passkey_config.mm answers those reads from this cache:
//
// - the probe (the real XPC call) runs only on a background thread, one at a time;
// - a read with an answer returns it at once and, when the answer is older than max_age, starts a
//   refresh in the background;
// - the first read before any answer waits up to first_wait for the probe started at load; after
//   that no read waits at all;
// - a read with no answer gets the fallback: Chromium's pre-26.2 check (an iCloud account on the Mac).
//
// A wedged agent costs one parked background thread and one bounded wait, never a hung app.
// Header-only, no CEF and no Apple SDK: scripts/cmux-next/test-passkey-config-cache-cpp.sh.
#pragma once

#include <chrono>
#include <condition_variable>
#include <functional>
#include <memory>
#include <mutex>
#include <utility>

namespace cmux_shim {

class PasskeyConfigCache {
 public:
  using Clock = std::chrono::steady_clock;
  using Probe = std::function<bool()>;
  using Fallback = std::function<bool()>;
  // Runs its argument off the calling thread (a GCD queue in the shim, a thread in tests).
  using Spawn = std::function<void(std::function<void()>)>;

  PasskeyConfigCache(Probe probe, Fallback fallback, Spawn spawn, std::chrono::milliseconds first_wait,
                     std::chrono::milliseconds max_age)
      : state_(std::make_shared<State>()),
        probe_(std::move(probe)),
        fallback_(std::move(fallback)),
        spawn_(std::move(spawn)),
        first_wait_(first_wait),
        max_age_(max_age) {}

  // Starts a probe unless one is running. Called at load, long before Chromium's first read.
  void Start() {
    std::unique_lock<std::mutex> lock(state_->mutex);
    StartLocked(lock);
  }

  // Never blocks longer than first_wait, and that only once per process.
  bool Answer() {
    std::unique_lock<std::mutex> lock(state_->mutex);
    if (!state_->has_value && !state_->waited) {
      state_->waited = true;
      if (!state_->in_flight) StartLocked(lock);
      state_->changed.wait_for(lock, first_wait_, [this] { return state_->has_value; });
    }
    if (state_->has_value) {
      bool value = state_->value;
      if (Clock::now() - state_->answered_at >= max_age_) StartLocked(lock);
      return value;
    }
    StartLocked(lock);
    lock.unlock();
    return fallback_();
  }

  // For tests and diagnostics: 1 yes, 0 no, -1 no answer yet.
  int Cached() const {
    std::lock_guard<std::mutex> lock(state_->mutex);
    return state_->has_value ? (state_->value ? 1 : 0) : -1;
  }

  int ProbesStarted() const {
    std::lock_guard<std::mutex> lock(state_->mutex);
    return state_->probes_started;
  }

 private:
  // Shared with the probe's thread, which may outlive the cache (a wedged probe never returns).
  struct State {
    mutable std::mutex mutex;
    std::condition_variable changed;
    bool has_value = false;
    bool value = false;
    bool in_flight = false;
    bool waited = false;
    int probes_started = 0;
    Clock::time_point answered_at;
  };

  void StartLocked(std::unique_lock<std::mutex>&) {
    if (state_->in_flight) return;
    state_->in_flight = true;
    ++state_->probes_started;
    std::shared_ptr<State> state = state_;
    Probe probe = probe_;
    spawn_([state, probe] {
      bool value = probe();
      std::lock_guard<std::mutex> lock(state->mutex);
      state->value = value;
      state->has_value = true;
      state->in_flight = false;
      state->answered_at = Clock::now();
      state->changed.notify_all();
    });
  }

  std::shared_ptr<State> state_;
  Probe probe_;
  Fallback fallback_;
  Spawn spawn_;
  std::chrono::milliseconds first_wait_;
  std::chrono::milliseconds max_age_;
};

}  // namespace cmux_shim
