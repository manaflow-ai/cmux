// Safe Browsing's hold on frame requests, without CEF
// (scripts/cmux-next/test-shim-safe-browsing-cpp.sh compiles it alone).
//
// A main-frame or subframe request to an http or https URL waits
// (OnBeforeResourceLoad returns RV_CONTINUE_ASYNC) until the host answers
// its token with cmux_shim_safe_browsing_answer: go on, or refuse. The
// request's IO-thread callback and the host's main-thread answer meet here,
// under one lock.
#pragma once

#include <cstdint>
#include <map>
#include <mutex>
#include <string_view>
#include <utility>

namespace cmux_shim {

// The requests Safe Browsing looks at: a document's own load (a main frame or
// a subframe) to a web address. Subresources, cmux pages, extensions, data:
// and blob: are never held.
inline bool SafeBrowsingChecksURL(std::string_view url) {
  const size_t colon = url.find(':');
  if (colon == std::string_view::npos) return false;
  std::string scheme;
  for (char c : url.substr(0, colon)) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    scheme.push_back(c);
  }
  return (scheme == "http" || scheme == "https") && url.substr(colon).rfind("://", 0) == 0;
}

// Callback is CefRefPtr<CefCallback> in the shim, a fake in the test.
template <typename Callback>
class SafeBrowsingGate {
 public:
  // The host's answer for a waiting request.
  enum class Answer { kUnknown, kContinue, kRefuse };

  // A request starts waiting; its token (never 0, unique in a process).
  int Hold(Callback callback) {
    std::lock_guard<std::mutex> lock(mutex_);
    const int token = next_;
    next_ = next_ == INT32_MAX ? 1 : next_ + 1;
    waiting_.emplace(token, std::move(callback));
    return token;
  }

  // The host answered: hands the waiting callback to the caller (who
  // continues or cancels it outside the lock). kUnknown when the token is
  // not waiting (answered already, or cleared at shutdown).
  Answer Take(int token, bool refuse, Callback* out) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = waiting_.find(token);
    if (it == waiting_.end()) return Answer::kUnknown;
    *out = std::move(it->second);
    waiting_.erase(it);
    return refuse ? Answer::kRefuse : Answer::kContinue;
  }

  // Before CefShutdown: every waiting callback is released (Chromium
  // cancels a request whose callback goes unanswered).
  void Clear() {
    std::lock_guard<std::mutex> lock(mutex_);
    waiting_.clear();
  }

  size_t size() {
    std::lock_guard<std::mutex> lock(mutex_);
    return waiting_.size();
  }

 private:
  std::mutex mutex_;
  int next_ = 1;
  std::map<int, Callback> waiting_;
};

}  // namespace cmux_shim
