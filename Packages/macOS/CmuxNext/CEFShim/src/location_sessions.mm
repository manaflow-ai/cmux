// Pages' location sessions in the capture worker (location_sessions.h).

#include "location_sessions.h"

namespace cmux_capture {

std::string LocationSessions::OriginOf(const std::string& url) {
  std::string rest = url;
  // A blob URL's origin is its inner URL's ("blob:https://maps.example/<uuid>").
  if (rest.rfind("blob:", 0) == 0) rest.erase(0, 5);
  const size_t scheme_end = rest.find("://");
  if (scheme_end == std::string::npos || scheme_end == 0) return "";
  const size_t host_start = scheme_end + 3;
  const size_t host_end = rest.find_first_of("/?#", host_start);
  std::string authority = rest.substr(host_start, host_end == std::string::npos ? std::string::npos : host_end - host_start);
  // Chromium's canonical URLs keep no user info in an origin.
  const size_t at = authority.rfind('@');
  if (at != std::string::npos) authority.erase(0, at + 1);
  return rest.substr(0, scheme_end) + "://" + authority;
}

bool LocationSessions::Allow(int64_t browser, const std::string& requesting_origin, const Open& open) {
  const std::string origin = OriginOf(requesting_origin);
  // The tab shows the page that asked, whatever its last commit said.
  tabs_[browser] = origin;
  if (origin.empty()) return false;
  const uint64_t id = ++requests_;
  if (!open(id, browser, origin)) return false;
  sessions_[origin].insert(id);
  return true;
}

void LocationSessions::Navigated(int64_t browser, const std::string& url, const Close& close) {
  if (url == "about:blank" || url.rfind("about:blank#", 0) == 0 || url.rfind("about:blank?", 0) == 0 ||
      url == "about:srcdoc") {
    return;
  }
  const std::string origin = OriginOf(url);
  std::string& shown = tabs_[browser];
  if (shown == origin) return;
  const std::string left = shown;
  shown = origin;
  Leave(left, close);
}

void LocationSessions::Closed(int64_t browser, const Close& close) {
  auto tab = tabs_.find(browser);
  if (tab == tabs_.end()) return;
  const std::string left = tab->second;
  tabs_.erase(tab);
  Leave(left, close);
}

void LocationSessions::Leave(const std::string& origin, const Close& close) {
  if (origin.empty() || !sessions_.count(origin)) return;
  for (const auto& [browser, shown] : tabs_) {
    if (shown == origin) return;
  }
  sessions_.erase(origin);
  // A worker that is gone took the session with it.
  close(origin);
}

std::string LocationSessions::Refused(uint64_t id) {
  for (auto it = sessions_.begin(); it != sessions_.end(); ++it) {
    if (!it->second.erase(id)) continue;
    if (!it->second.empty()) return "";
    const std::string origin = it->first;
    sessions_.erase(it);
    return origin;
  }
  return "";
}

std::vector<std::string> LocationSessions::Gone() {
  std::vector<std::string> origins;
  for (const auto& [origin, opens] : sessions_) origins.push_back(origin);
  sessions_.clear();
  return origins;
}

std::vector<int64_t> LocationSessions::TabsOn(const std::string& origin) const {
  std::vector<int64_t> tabs;
  for (const auto& [browser, shown] : tabs_) {
    if (!origin.empty() && shown == origin) tabs.push_back(browser);
  }
  return tabs;
}

}  // namespace cmux_capture
