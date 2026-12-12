#include <cassert>
#include <iostream>

#include "../src/cookie_import_freshness.h"

// Chromium times: microseconds since 1601.
constexpr int64_t kChromeSignIn = 13'400'000'000'000'000;
constexpr int64_t kCmuxSignInLater = kChromeSignIn + 3'600'000'000;  // an hour later

int main() {
  using cmux_shim::DestinationCookies;

  // The person signed in again inside cmux after Chrome's session cookie was set. A later change
  // of any github.com cookie in Chrome re-imports github.com: cmux's newer session stays.
  DestinationCookies held({"github.com"});
  held.Add("user_session", "github.com", "/", kCmuxSignInLater);
  assert(held.KeepsNewer("user_session", "github.com", "/", kChromeSignIn));
  // The leading dot does not make it another cookie.
  held.Add("logged_in", ".github.com", "/", kCmuxSignInLater);
  assert(held.KeepsNewer("logged_in", "github.com", "/", kChromeSignIn));

  // Chrome signed in again after cmux did: Chrome's newer cookie replaces cmux's.
  assert(!held.KeepsNewer("user_session", "github.com", "/", kCmuxSignInLater + 1));
  // The same cookie as cmux's (an earlier import of it, same creation): written again, so a
  // refreshed expiry or flag from the source still comes over.
  assert(!held.KeepsNewer("user_session", "github.com", "/", kCmuxSignInLater));
  // A cookie cmux does not hold, or another path or name of the site: written.
  assert(!held.KeepsNewer("_octo", "github.com", "/", kChromeSignIn));
  assert(!held.KeepsNewer("user_session", "github.com", "/settings", kChromeSignIn));

  // Two cookies of one identity (a host-only and a domain one): the newest counts.
  DestinationCookies both({"example.com"});
  both.Add("sid", "example.com", "/", kChromeSignIn - 10);
  both.Add("sid", ".example.com", "/", kCmuxSignInLater);
  assert(both.KeepsNewer("sid", "example.com", "/", kChromeSignIn));

  // Only the import's sites are kept: the rest of the jar is not held in memory.
  DestinationCookies only({"a.example"});
  only.Add("sid", "b.example", "/", kCmuxSignInLater);
  assert(only.size() == 0);
  assert(!only.KeepsNewer("sid", "b.example", "/", kChromeSignIn));

  std::cout << "cookie import freshness: ok\n";
  return 0;
}
