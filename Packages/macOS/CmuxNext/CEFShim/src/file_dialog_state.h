// The shim's file chooser bookkeeping, with no CEF
// (scripts/cmux-next/test-shim-file-dialog-cpp.sh compiles it alone).
// A page's <input type=file> goes to the host app (CMUX_SHIM_FILE_DIALOG);
// the host answers through cmux_shim_file_dialog_answer. Each request is
// answered at most once; a closed or crashed browser cancels its requests.
#pragma once

#include <map>
#include <set>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace cmux_shim {

// Pending requests by dialog id (1, 2, 3, ... never reused), with the
// browser each belongs to. Callback is CefRefPtr<CefFileDialogCallback> in
// the shim, a fake in the test.
template <typename Callback>
class FileDialogs {
 public:
  int Add(int browser_id, Callback callback) {
    const int id = ++last_id_;
    pending_.emplace(id, Entry{browser_id, std::move(callback)});
    return id;
  }

  // The request's callback, removed; nullopt when it is unknown or answered.
  std::optional<Callback> Take(int dialog_id) {
    auto it = pending_.find(dialog_id);
    if (it == pending_.end()) return std::nullopt;
    Callback callback = std::move(it->second.callback);
    pending_.erase(it);
    return callback;
  }

  // Every pending request of the browser, removed (it closed or crashed).
  std::vector<Callback> TakeAll(int browser_id) {
    std::vector<Callback> taken;
    for (auto it = pending_.begin(); it != pending_.end();) {
      if (it->second.browser_id == browser_id) {
        taken.push_back(std::move(it->second.callback));
        it = pending_.erase(it);
      } else {
        ++it;
      }
    }
    return taken;
  }

 private:
  struct Entry {
    int browser_id;
    Callback callback;
  };
  int last_id_ = 0;
  std::map<int, Entry> pending_;
};

// Which browsers send their choosers to the host: every one while the host
// asked for all (cmux_shim_set_file_dialogs, an agent's file offer), else only
// the browsers it named (cmux_shim_browser_set_file_dialogs, a cmux page that
// records the person's pick). Every other page keeps Chromium's own panel.
class FileDialogRoutes {
 public:
  void SetAll(bool on) { all_ = on; }
  void Set(int browser_id, bool on) {
    if (on) {
      browsers_.insert(browser_id);
    } else {
      browsers_.erase(browser_id);
    }
  }
  // The browser closed: a new one never inherits its id's routing.
  void Forget(int browser_id) { browsers_.erase(browser_id); }
  bool ToHost(int browser_id) const { return all_ || browsers_.count(browser_id) != 0; }

 private:
  bool all_ = false;
  std::set<int> browsers_;
};

// The host's answer: absolute paths, one per line. Empty means cancel;
// relative paths are dropped (the host only gives panel URLs).
inline std::vector<std::string> SplitPaths(std::string_view text) {
  std::vector<std::string> paths;
  size_t start = 0;
  while (start <= text.size()) {
    size_t end = text.find('\n', start);
    if (end == std::string_view::npos) end = text.size();
    std::string_view line = text.substr(start, end - start);
    if (!line.empty() && line.front() == '/') paths.emplace_back(line);
    start = end + 1;
  }
  return paths;
}

// A single-file mode (open, save) keeps the first path only.
inline std::vector<std::string> KeepForMode(std::vector<std::string> paths, bool multiple) {
  if (!multiple && paths.size() > 1) paths.resize(1);
  return paths;
}

// Chromium's accept filters (MIME types, ".ext") for the event, one per line.
inline std::string JoinFilters(const std::vector<std::string>& filters) {
  std::string joined;
  for (const auto& filter : filters) {
    if (!joined.empty()) joined.push_back('\n');
    joined += filter;
  }
  return joined;
}

// True when a semicolon-delimited accept filter or extension entry contains
// ".mhtml" or ".mht" (ASCII case-insensitive).
inline bool ContainsMhtmlExtension(std::string_view entry) {
  size_t start = 0;
  while (start <= entry.size()) {
    size_t end = entry.find(';', start);
    if (end == std::string_view::npos) end = entry.size();
    std::string_view token = entry.substr(start, end - start);
    while (!token.empty() && (token.front() == ' ' || token.front() == '\t')) token.remove_prefix(1);
    while (!token.empty() && (token.back() == ' ' || token.back() == '\t')) token.remove_suffix(1);
    if (token.size() == 6 || token.size() == 4) {
      std::string lower;
      lower.reserve(token.size());
      for (unsigned char c : token) {
        lower.push_back(static_cast<char>(c >= 'A' && c <= 'Z' ? c - 'A' + 'a' : c));
      }
      if (lower == ".mhtml" || lower == ".mht") return true;
    }
    if (end == entry.size()) break;
    start = end + 1;
  }
  return false;
}

// CEF's CefFileDialogCallback::Continue takes only file paths (no filter
// index), so CefFileDialogManager::SelectFileDoneByDelegateCallback always
// calls listener->FileSelected(file, /*index=*/0). Chromium's
// SavePackageFilePicker (IDC_SAVE_PAGE on a savable HTML document) treats
// `index` as 1-based with save_types_[0] == SAVE_PAGE_TYPE_UNKNOWN (-1),
// which hits NOTREACHED() (SIGTRAP) in SavePackage::Init whenever index == 0.
//
// SavePackageFilePicker passes mode FILE_DIALOG_SAVE (3), an empty title, and
// the single-extension MHTML filter {"mhtml"} (its multi-extension HTML
// entries {"html", "htm"} are skipped by CEF's SelectFileToFileChooserParams),
// so accept_filters/accept_extensions contain ".mhtml". Never intercept such a
// dialog in CefDialogHandler::OnFileDialog: returning false lets Chromium's
// native save panel supply the real 1-based index on child-window pages, and
// cancels cleanly on in-tree pages (where the host runs its own Save Page As
// flow without SavePackageFilePicker).
inline bool IsUnsafeSavePackageDialog(int mode,
                                      std::string_view title,
                                      const std::vector<std::string>& accept_filters,
                                      const std::vector<std::string>& accept_extensions) {
  if (mode != 3) return false;  // FILE_DIALOG_SAVE only
  if (!title.empty()) return false;
  for (const auto& entry : accept_filters) {
    if (ContainsMhtmlExtension(entry)) return true;
  }
  for (const auto& entry : accept_extensions) {
    if (ContainsMhtmlExtension(entry)) return true;
  }
  return false;
}

// Whether OnFileDialog should route this dialog to the host app instead of
// letting Chromium handle (or cancel) it.
inline bool ShouldRouteFileDialogToHost(const FileDialogRoutes& routes,
                                        int browser_id,
                                        int mode,
                                        std::string_view title,
                                        const std::vector<std::string>& accept_filters,
                                        const std::vector<std::string>& accept_extensions) {
  if (!routes.ToHost(browser_id)) return false;
  if (IsUnsafeSavePackageDialog(mode, title, accept_filters, accept_extensions)) return false;
  return true;
}

}  // namespace cmux_shim
