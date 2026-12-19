// Which imported cookies may replace the one a cmux profile already holds
// (browser import and `browser.import.cookieSync`). Pure, no CEF: tested by
// CEFShim/tests/cookie_import_freshness_test.cpp.
//
// A sync re-imports every cookie of a site whose cookies changed in the source
// browser. Without this check, a cookie the person set in cmux after the
// source's copy (they signed in again inside cmux) was replaced by the
// source's older value at the next change of any cookie of that site, and the
// cmux session ended. Chromium gives a cookie a new creation time whenever its
// value changes (CookieMonster inherits it only for an identical value), so
// the later creation is the newer cookie: the source's wins only when it is
// not older than cmux's.
#pragma once

#include <cstdint>
#include <string>
#include <unordered_map>
#include <unordered_set>

namespace cmux_shim {

// A domain without its leading dot: a host-only and a domain cookie of one
// site count as the same site (the importer's host keys and the cookies CEF
// lists may differ in it).
inline std::string CookieSite(const std::string& domain) {
  return !domain.empty() && domain.front() == '.' ? domain.substr(1) : domain;
}

// Name, site and path: what a write replaces.
inline std::string CookieIdentity(const std::string& name, const std::string& domain, const std::string& path) {
  std::string identity = name;
  identity.push_back('\0');
  identity += CookieSite(domain);
  identity.push_back('\0');
  identity += path;
  return identity;
}

// The cookies a cmux profile holds for the sites of one import: the newest
// creation time per identity.
class DestinationCookies {
 public:
  // Only cookies of `sites` (CookieSite form) are kept by Add.
  explicit DestinationCookies(std::unordered_set<std::string> sites) : sites_(std::move(sites)) {}

  void Add(const std::string& name, const std::string& domain, const std::string& path, int64_t creation) {
    if (!sites_.count(CookieSite(domain))) return;
    auto [it, inserted] = newest_.emplace(CookieIdentity(name, domain, path), creation);
    if (!inserted && creation > it->second) it->second = creation;
  }

  // True when cmux holds this cookie with a later creation than the source's:
  // the import leaves cmux's cookie as it is. An equal or older cmux cookie
  // is replaced, and a cookie cmux does not hold is written.
  bool KeepsNewer(const std::string& name, const std::string& domain, const std::string& path,
                  int64_t source_creation) const {
    auto it = newest_.find(CookieIdentity(name, domain, path));
    return it != newest_.end() && it->second > source_creation;
  }

  size_t size() const { return newest_.size(); }

 private:
  std::unordered_set<std::string> sites_;
  std::unordered_map<std::string, int64_t> newest_;
};

}  // namespace cmux_shim
