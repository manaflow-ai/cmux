// Pure routing decision for cookie import (CMUX-2536): decides whether a
// cookie row uses standard CefCookieManager::SetCookie, fork API 44
// cmux_set_partitioned_cookie, or MUST fail closed so a CHIPS partitioned
// cookie is never silently downgraded to an unpartitioned cookie.
#pragma once

#include <string>

namespace cmux_shim {

constexpr int kSecurityParityApiVersion = 44;

enum class CookieImportRoute {
  kStandard,
  kPartitioned,
  kRejectFailClosed,
};

inline bool HasEmbeddedNul(const std::string& value) {
  return value.find('\0') != std::string::npos;
}

inline int SanitizeCookieSameSite(int raw_same_site) {
  // cef_cookie_same_site_t valid values: 0 (UNSPECIFIED) .. 3 (STRICT).
  if (raw_same_site < 0 || raw_same_site > 3) {
    return 0;
  }
  return raw_same_site;
}

inline CookieImportRoute DecideCookieImportRoute(const std::string& partition_top_level_site,
                                                 bool has_partitioned_api,
                                                 bool is_secure) {
  if (partition_top_level_site.empty()) {
    return CookieImportRoute::kStandard;
  }
  // Never pass a string containing an embedded NUL to a C API: a leading NUL
  // would turn into "" at c_str() and silently store the cookie unpartitioned.
  if (HasEmbeddedNul(partition_top_level_site)) {
    return CookieImportRoute::kRejectFailClosed;
  }
  // CHIPS (RFC / Chromium CanonicalCookie) requires Secure and API 44 support.
  // Never downgrade a partitioned cookie to an unpartitioned SetCookie call.
  if (!has_partitioned_api || !is_secure) {
    return CookieImportRoute::kRejectFailClosed;
  }
  return CookieImportRoute::kPartitioned;
}

}  // namespace cmux_shim
