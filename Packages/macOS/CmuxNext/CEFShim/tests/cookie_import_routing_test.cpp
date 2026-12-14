#include <cassert>
#include <iostream>
#include <string>

#include "../src/cookie_import_routing.h"

int main() {
  using cmux_shim::CookieImportRoute;
  using cmux_shim::DecideCookieImportRoute;
  using cmux_shim::HasEmbeddedNul;
  using cmux_shim::SanitizeCookieSameSite;

  // Unpartitioned cookies always use the standard CefCookieManager path.
  assert(DecideCookieImportRoute("", false, false) == CookieImportRoute::kStandard);
  assert(DecideCookieImportRoute("", true, true) == CookieImportRoute::kStandard);

  // CHIPS partitioned cookies require API 44 AND Secure flag; otherwise fail closed.
  assert(DecideCookieImportRoute("https://top.example.com", true, true) ==
         CookieImportRoute::kPartitioned);
  assert(DecideCookieImportRoute("https://top.example.com", false, true) ==
         CookieImportRoute::kRejectFailClosed);
  assert(DecideCookieImportRoute("https://top.example.com", true, false) ==
         CookieImportRoute::kRejectFailClosed);
  assert(DecideCookieImportRoute("https://top.example.com", false, false) ==
         CookieImportRoute::kRejectFailClosed);

  // Embedded NUL in partition_top_level_site must fail closed (never truncate to "" at c_str()).
  const std::string leading_nul("\0https://top.example.com", 24);
  assert(HasEmbeddedNul(leading_nul));
  assert(DecideCookieImportRoute(leading_nul, true, true) ==
         CookieImportRoute::kRejectFailClosed);
  const std::string mid_nul("https://top.example.com\0evil", 28);
  assert(HasEmbeddedNul(mid_nul));
  assert(DecideCookieImportRoute(mid_nul, true, true) ==
         CookieImportRoute::kRejectFailClosed);

  // same_site out-of-range values clamp to UNSPECIFIED (0).
  assert(SanitizeCookieSameSite(-1) == 0);
  assert(SanitizeCookieSameSite(0) == 0);
  assert(SanitizeCookieSameSite(1) == 1);
  assert(SanitizeCookieSameSite(2) == 2);
  assert(SanitizeCookieSameSite(3) == 3);
  assert(SanitizeCookieSameSite(4) == 0);

  std::cout << "cookie_import_routing_test: ok\n";
  return 0;
}
