// Download and popup bookkeeping of the shim that needs no CEF
// (scripts/cmux-next/test-shim-downloads-cpp.sh compiles it alone).
#pragma once

#include <cstddef>
#include <cstdint>
#include <map>
#include <set>
#include <string>
#include <string_view>
#include <vector>

namespace cmux_shim {

// The schemes cmux_shim_download_url accepts: http, https, data and blob.
// Never file: (a page or a caller must not copy local files) or anything
// else.
inline bool IsDownloadableUrl(std::string_view url) {
  const size_t colon = url.find(':');
  if (colon == std::string_view::npos || colon == 0) return false;
  std::string scheme;
  for (char c : url.substr(0, colon)) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '+' || c == '-' || c == '.')) return false;
    scheme.push_back(c);
  }
  return scheme == "http" || scheme == "https" || scheme == "data" || scheme == "blob";
}

// The running downloads by shim token. Chromium counts download ids per
// request context (profile), so two profiles both have a download 1: the
// shim gives each OnBeforeDownload its own token (1, 2, 3, ... never reused
// in a process) and maps (context, Chromium id) to it. Every event and every
// host call uses the token. A download leaves the table when it ends, so a
// later update of it (or of an id Chromium sent before OnBeforeDownload) is
// ignored.
//
// Context is the request context (compared with `same`), Before the
// OnBeforeDownload callback, Item the latest OnDownloadUpdated callback.
template <typename Context, typename Before, typename Item>
class DownloadTable {
 public:
  using Same = bool (*)(const Context&, const Context&);
  enum class Control { kUnknown, kApply, kHeld };

  explicit DownloadTable(Same same) : same_(same) {}

  // OnBeforeDownload: a new download; returns its token (never 0). A
  // download still running asks again when Chromium resumes it after an
  // interruption: it keeps its token (the host's row and file), with the
  // new callback waiting for the host's answer.
  int Begin(const Context& context, uint32_t id, Before before, int browser_id = 0) {
    for (Entry& entry : entries_) {
      if (entry.id == id && same_(entry.context, context)) {
        entry.before = before;
        entry.has_before = true;
        if (browser_id != 0) entry.browser_id = browser_id;
        return entry.token;
      }
    }
    const int token = next_;
    next_ = next_ == INT32_MAX ? 1 : next_ + 1;
    Entry entry;
    entry.token = token;
    entry.context = context;
    entry.id = id;
    entry.browser_id = browser_id;
    entry.before = before;
    entries_.push_back(entry);
    return token;
  }

  // Looks up the Chromium browser and download id for a live token.
  bool Lookup(int token, int* browser_id, uint32_t* chromium_id) const {
    for (const Entry& entry : entries_) {
      if (entry.token == token) {
        if (browser_id) *browser_id = entry.browser_id;
        if (chromium_id) *chromium_id = entry.id;
        return true;
      }
    }
    return false;
  }

  // Records a danger_type / insecure_status / final_url observation for a live
  // token. Returns true only when any field changed from the last recorded
  // state, so progress updates do not spam duplicate DOWNLOAD_SECURITY events.
  bool NoteSecurity(int token, int danger_type, int insecure_status, const std::string& final_url = "") {
    Entry* entry = Find(token);
    if (!entry) return false;
    const bool url_changed = !final_url.empty() && final_url != entry->last_url;
    if (entry->last_danger_type == danger_type && entry->last_insecure_status == insecure_status && !url_changed) {
      return false;
    }
    entry->last_danger_type = danger_type;
    entry->last_insecure_status = insecure_status;
    if (!final_url.empty()) entry->last_url = final_url;
    return true;
  }

  // The token of an update of `id` in `context`; 0 when the download has
  // no token (no OnBeforeDownload yet) or already ended.
  int TokenOf(const Context& context, uint32_t id) const {
    for (const Entry& entry : entries_) {
      if (entry.id == id && same_(entry.context, context)) return entry.token;
    }
    return 0;
  }

  // The answer to DOWNLOAD_STARTED takes the OnBeforeDownload callback
  // (once). False when the token is not waiting.
  bool TakeBefore(int token, Before* out) {
    Entry* entry = Find(token);
    if (!entry || !entry->has_before) return false;
    *out = entry->before;
    entry->before = Before();
    entry->has_before = false;
    return true;
  }

  // A running update: remembers its callback. True when a cancel arrived
  // before this first callback and must be applied now (once).
  bool Running(int token, Item item) {
    Entry* entry = Find(token);
    if (!entry) return false;
    entry->item = item;
    entry->has_item = true;
    const bool cancel = entry->cancel_held;
    entry->cancel_held = false;
    return cancel;
  }

  // A host command (0 cancel, 1 pause, 2 resume). kApply: run it on *out.
  // kHeld: a cancel before the first update, applied by Running.
  // kUnknown: no such running download (or pause/resume before an update).
  Control Command(int token, int command, Item* out) {
    Entry* entry = Find(token);
    if (!entry || command < 0 || command > 2) return Control::kUnknown;
    if (entry->has_item) {
      *out = entry->item;
      return Control::kApply;
    }
    if (command != 0) return Control::kUnknown;
    entry->cancel_held = true;
    return Control::kHeld;
  }

  // DOWNLOAD_DONE (or a cancel answer): forget the download.
  void Finish(int token) {
    for (size_t i = 0; i < entries_.size(); ++i) {
      if (entries_[i].token == token) {
        entries_.erase(entries_.begin() + static_cast<std::ptrdiff_t>(i));
        return;
      }
    }
  }

  // Before CefShutdown: release every callback.
  void Clear() { entries_.clear(); }
  size_t size() const { return entries_.size(); }

 private:
  struct Entry {
    int token = 0;
    Context context{};
    uint32_t id = 0;
    int browser_id = 0;
    Before before{};
    bool has_before = true;
    Item item{};
    bool has_item = false;
    bool cancel_held = false;
    int last_danger_type = 0;
    int last_insecure_status = 0;
    std::string last_url;
  };

  Entry* Find(int token) {
    for (Entry& entry : entries_) {
      if (entry.token == token) return &entry;
    }
    return nullptr;
  }

  Same same_;
  int next_ = 1;
  std::vector<Entry> entries_;
};

// A popup an opener asked for (OnBeforePopup), waiting for the popup's
// OnAfterCreated.
struct PendingPopup {
  int popup_id = 0;
  std::string url;
  int disposition = 0;
  bool user_gesture = false;
  std::string features;
  int64_t at_ms = 0;
};

// The pending popups of each opener. The clock is the caller's: every call
// passes `now_ms` (steady milliseconds), so tests need no sleeps.
class PendingPopups {
 public:
  // A popup older than this did not cause an OnAfterCreated now: 5 s,
  // Chrome's user-activation lifetime (a gesture is spent after that).
  static constexpr int64_t kLifetimeMs = 5000;
  static constexpr size_t kLimit = 8;
  // The popup id of a link the page opened through Chromium's OpenURLFromTab
  // (a Command-click or middle click on a link): it has no popup id.
  static constexpr int kLinkOpen = -1;

  void Remember(int opener, PendingPopup popup) {
    Expire(popup.at_ms);
    entries_.push_back(Entry{opener, std::move(popup)});
    size_t count = 0;
    for (const Entry& entry : entries_) count += entry.opener == opener ? 1 : 0;
    for (size_t i = 0; count > kLimit && i < entries_.size();) {
      if (entries_[i].opener == opener) {
        entries_.erase(entries_.begin() + static_cast<std::ptrdiff_t>(i));
        --count;
      } else {
        ++i;
      }
    }
  }

  // Chromium refused the popup after OnBeforePopup (OnBeforePopupAborted).
  void Abort(int opener, int popup_id) {
    for (size_t i = 0; i < entries_.size(); ++i) {
      if (entries_[i].opener == opener && entries_[i].popup.popup_id == popup_id) {
        entries_.erase(entries_.begin() + static_cast<std::ptrdiff_t>(i));
        return;
      }
    }
  }

  // The popup of `opener` a new tab belongs to: the oldest live one whose
  // target URL is exactly `url`, a popup before a link open (a page's
  // window.open of the URL its link opens takes its own popup; the link open
  // stays for the link's tab). False when `url` is unknown (empty) or no live
  // record has it: a tab that cannot be matched gets no popup, so no
  // disposition and no user gesture (never a guess).
  bool Take(int opener, const std::string& url, int64_t now_ms, PendingPopup* out) {
    Expire(now_ms);
    if (url.empty()) return false;
    for (const bool link_open : {false, true}) {
      for (size_t i = 0; i < entries_.size(); ++i) {
        const Entry& entry = entries_[i];
        if (entry.opener != opener || entry.popup.url != url || (entry.popup.popup_id == kLinkOpen) != link_open) continue;
        *out = std::move(entries_[i].popup);
        entries_.erase(entries_.begin() + static_cast<std::ptrdiff_t>(i));
        return true;
      }
    }
    return false;
  }

  // The link open (kLinkOpen) a tab with no opener belongs to: the oldest live
  // one of any page whose URL is exactly `url`; `opener` gets its page. False
  // for an unknown (empty) URL, as for Take. Popups are never taken here: a
  // popup goes only with a tab its own page opened.
  bool TakeLinkOpen(const std::string& url, int64_t now_ms, int* opener, PendingPopup* out) {
    Expire(now_ms);
    if (url.empty()) return false;
    for (size_t i = 0; i < entries_.size(); ++i) {
      if (entries_[i].popup.popup_id != kLinkOpen || entries_[i].popup.url != url) continue;
      *opener = entries_[i].opener;
      *out = std::move(entries_[i].popup);
      entries_.erase(entries_.begin() + static_cast<std::ptrdiff_t>(i));
      return true;
    }
    return false;
  }

  // The one live popup of `opener` (not a link open), for a tab whose URL is
  // still unknown when it is inserted (a window.open: the opener's renderer
  // starts the load later). False when it has none or more than one: two
  // cannot be told apart without a URL.
  bool TakeOnly(int opener, int64_t now_ms, PendingPopup* out) {
    Expire(now_ms);
    size_t found = entries_.size();
    for (size_t i = 0; i < entries_.size(); ++i) {
      if (entries_[i].opener != opener || entries_[i].popup.popup_id == kLinkOpen) continue;
      if (found != entries_.size()) return false;
      found = i;
    }
    if (found == entries_.size()) return false;
    *out = std::move(entries_[found].popup);
    entries_.erase(entries_.begin() + static_cast<std::ptrdiff_t>(found));
    return true;
  }

  // The opener closed.
  void Forget(int opener) {
    for (size_t i = 0; i < entries_.size();) {
      if (entries_[i].opener == opener) {
        entries_.erase(entries_.begin() + static_cast<std::ptrdiff_t>(i));
      } else {
        ++i;
      }
    }
  }

  size_t size() const { return entries_.size(); }

 private:
  struct Entry {
    int opener;
    PendingPopup popup;
  };

  void Expire(int64_t now_ms) {
    for (size_t i = 0; i < entries_.size();) {
      const int64_t age = now_ms - entries_[i].popup.at_ms;
      if (age > kLifetimeMs || age < 0) {
        entries_.erase(entries_.begin() + static_cast<std::ptrdiff_t>(i));
      } else {
        ++i;
      }
    }
  }

  std::vector<Entry> entries_;
};

// A tab Chromium made with no URL yet at its AFTER_CREATED takes no popup
// there: a Command-click's tab (no opener; Chromium starts its navigation
// only after it made the tab) and a window.open's from a Command-click (its
// opener is known). It gets its popup or link open when Chromium inserts it
// into a window, where its URL is known: AFTER_CREATED's packing, with the
// popup's features and URL, for the popup of `opener` (or, with no opener,
// the link open of any page) whose URL is `visible`, or with no URL yet the
// only popup of `opener`, its gesture dropped; else 0 (nothing to change). Only a tab noted at its creation
// (`unmatched`: the time it was noted; it leaves it) is matched, only once, and only within a record's lifetime
// of its note (a tab noted, placed, then moved much later takes nothing).
inline int64_t TakeInsertedCreatedBy(PendingPopups& popups, std::map<int, int64_t>& unmatched, int browser, int opener,
                                     const std::string& visible, int64_t now_ms, std::string* features,
                                     std::string* url) {
  const auto noted = unmatched.find(browser);
  if (noted == unmatched.end()) return 0;
  const int64_t age = now_ms - noted->second;
  unmatched.erase(noted);
  if (age > PendingPopups::kLifetimeMs || age < 0) return 0;
  PendingPopup popup;
  bool found = opener > 0 ? popups.Take(opener, visible, now_ms, &popup)
                           : popups.TakeLinkOpen(visible, now_ms, &opener, &popup);
  // No URL yet (a window.open): the page's only popup, without its gesture,
  // since nothing but the page ties the two.
  if (!found && opener > 0 && visible.empty() && popups.TakeOnly(opener, now_ms, &popup)) {
    found = true;
    popup.user_gesture = false;
  }
  if (!found) return 0;
  *features = popup.features;
  *url = popup.url;
  const int disposition = (popup.disposition & 0xffff) | (popup.user_gesture ? 1 << 16 : 0);
  return (static_cast<int64_t>(opener) << 32) | static_cast<uint32_t>(disposition);
}

// What a tab Chromium created itself says at its AFTER_CREATED: b's packing,
// opener << 32 | user_gesture << 16 | disposition, with the popup's window
// features and target URL. `opener` is the new tab's opener (0 when it has
// none) and `visible` its pending URL. A tab with no opener is the tab of a
// link its page opened (Command-click, middle click: OpenURLFromTab, which
// gives the new tab no opener) when a live link open has its URL: it names
// that page, the click's disposition and gesture. Any other tab with no
// opener gets 0.
inline int64_t TakeCreatedBy(PendingPopups& popups, int opener, const std::string& visible, int64_t now_ms,
                             std::string* features, std::string* url) {
  PendingPopup popup;
  bool found = false;
  if (opener <= 0) found = popups.TakeLinkOpen(visible, now_ms, &opener, &popup);
  if (opener <= 0) return 0;
  int disposition = 0;
  if (found || popups.Take(opener, visible, now_ms, &popup)) {
    disposition = (popup.disposition & 0xffff) | (popup.user_gesture ? 1 << 16 : 0);
    *features = popup.features;
    *url = popup.url;
  }
  return (static_cast<int64_t>(opener) << 32) | static_cast<uint32_t>(disposition);
}

}  // namespace cmux_shim
