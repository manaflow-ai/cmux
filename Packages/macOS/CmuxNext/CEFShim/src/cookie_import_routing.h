// Pure routing decision for cookie import (CMUX-2536): decides whether a
// cookie row uses standard CefCookieManager::SetCookie, fork API 44
// cmux_set_partitioned_cookie, or MUST fail closed so a CHIPS partitioned
// cookie is never silently downgraded to an unpartitioned cookie.
#pragma once

#include <string>

namespace cmux_shim {

enum class CookieImportRoute {
  kStandard,
  kPartitioned,
  kRejectFailClosed,
};

inline CookieImportRoute DecideCookieImportRoute(const std::string& partition_top_level_site,
                                                 bool has_partitioned_api,
                                                 bool is_secure) {
  if (partition_top_level_site.empty()) {
    return CookieImportRoute::kStandard;
  }
  // CHIPS (RFC / Chromium CanonicalCookie) requires Secure and API 44 support.
  // Never downgrade a partitioned cookie to an unpartitioned SetCookie call.
  if (!has_partitioned_api || !is_secure) {
    return CookieImportRoute::kRejectFailClosed;
  }
  return CookieImportRoute::kPartitioned;
}

}  // namespace cmux_shim
