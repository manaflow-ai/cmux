#pragma once

// Per-browser main-frame navigation guard state (shim_proxy.mm):
// bits 0-1 hold BrowserNavigationGuard (0 none, 1 loopbackOnly, 2 noLoopback, 3 exceptCloudDesktop);
// bit 2 holds the agent-driven mark (BrowserIsAgentDriven / NavigationRefusedForAgent).
// Pure C++ so CEFShim/tests/download_state_test.cpp exercises guard inheritance without CEF.
#include <map>

namespace cmux_shim {

constexpr int kStoreGuardMask = 3;
constexpr int kAgentGuardBit = 4;

class NavigationGuardTable {
 public:
  void Set(int browser_id, int mode) {
    if (mode == 0) {
      guards_.erase(browser_id);
    } else {
      guards_[browser_id] = mode;
    }
  }

  void Forget(int browser_id) { guards_.erase(browser_id); }

  int Mode(int browser_id) const {
    auto it = guards_.find(browser_id);
    return it == guards_.end() ? 0 : it->second;
  }

  int StoreMode(int browser_id) const { return Mode(browser_id) & kStoreGuardMask; }

  bool IsAgentDriven(int browser_id) const { return (Mode(browser_id) & kAgentGuardBit) != 0; }

  // Copies opener's guard to a newly created child browser synchronously before its first
  // OnBeforeBrowse runs, closing the race where window.open / target=_blank / Cmd-click could
  // commit a cross-store URL before Swift adopts the child and calls Set(). Never overwrites
  // an explicit guard already set on child_id.
  bool Inherit(int child_id, int opener_id) {
    if (child_id <= 0 || opener_id <= 0 || child_id == opener_id) return false;
    if (guards_.find(child_id) != guards_.end()) return false;
    auto it = guards_.find(opener_id);
    if (it == guards_.end() || it->second == 0) return false;
    guards_[child_id] = it->second;
    return true;
  }

 private:
  std::map<int, int> guards_;
};

}  // namespace cmux_shim
