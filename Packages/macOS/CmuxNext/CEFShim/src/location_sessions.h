// Pages' location sessions in the capture worker, as the app keeps them (plans/cmux-next/
// browser-permissions-shared-helper.md §7.2). shim_location.mm runs this on the UI thread; it holds
// no CEF type, so the worker's tests drive it against the real worker
// (cmux-tui/crates/cmux-rd-host/tests/app_client/driver.mm).
//
// Chromium's Allow of location is a one-time grant for the page's site (the fork's
// --cmux-capture-grants-once): it lasts while any tab shows that origin, and lapses when the last one
// closes or navigates away (or earlier, after Chromium's own limits). A second tab of the site gets
// positions without asking. So the worker keeps one session per origin, opened with the consent of a
// person's Allow, and this closes it when no tab shows the origin any more: never while a grant can
// still serve a page, never long after.
//
// A grant whose site has no session (the worker refused the open, took no line, or ended) would let a
// page skip cmux's question and get only denials: the caller revokes those grants (Refused, Gone and
// a false Allow name them), and the page asks again.
#pragma once

#include <cstdint>
#include <functional>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace cmux_capture {

class LocationSessions {
 public:
  // Mints a consent for `browser` and `origin` and sends that session's location_open as request
  // `id`; false when no worker took it.
  using Open = std::function<bool(uint64_t id, int64_t browser, const std::string& origin)>;
  // Sends `origin`'s location_close (Client::CloseLocation); false when no worker took it.
  using Close = std::function<bool(const std::string& origin)>;

  // The origin of a page's URL as sessions name it ("https://maps.example:8443"): Chromium's
  // canonical scheme and host, port only when not the default; a blob URL's is its inner URL's.
  // "" for a URL with no host part (data:, about:).
  static std::string OriginOf(const std::string& url);

  // The person allowed location for `requesting_origin` (the prompt's) in `browser`, in cmux's bar
  // or through cmux's site store: opens the site's session with that answer's consent (an open site
  // answers its status again). False when no worker took it: then the grant Chromium is about to
  // give has no session, and the caller revokes it in TabsOn(OriginOf(requesting_origin)).
  bool Allow(int64_t browser, const std::string& requesting_origin, const Open& open);
  // `browser`'s main frame committed `url`. about:blank and about:srcdoc keep the origin of the page
  // that made them, as Chromium's committed origin does. The site the tab left closes its session when
  // no tab shows it any more.
  void Navigated(int64_t browser, const std::string& url, const Close& close);
  // `browser` closed: the same for its site.
  void Closed(int64_t browser, const Close& close);
  // The worker refused request `id`: the site that has no session because of it (no other open of
  // it stands), whose grant the caller revokes; "" otherwise.
  std::string Refused(uint64_t id);
  // The worker ended: the sites it held sessions for, whose grants the caller revokes.
  std::vector<std::string> Gone();
  // The tabs showing `origin`, in order.
  std::vector<int64_t> TabsOn(const std::string& origin) const;
  // Whether any site, or `origin`, has a session.
  bool any() const { return !sessions_.empty(); }
  bool has(const std::string& origin) const { return sessions_.count(origin) != 0; }

 private:
  // Closes `origin`'s session when it has one and no tab shows it.
  void Leave(const std::string& origin, const Close& close);

  // Each tab's origin, as its main frame last committed ("" for none).
  std::map<int64_t, std::string> tabs_;
  // Sites with a session: the opens sent for each and not refused. A site whose every open was
  // refused has none.
  std::map<std::string, std::set<uint64_t>> sessions_;
  uint64_t requests_ = 0;
};

}  // namespace cmux_capture
