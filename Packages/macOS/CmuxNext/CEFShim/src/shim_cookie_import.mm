// Browser import (plans/cmux-next/browser.md, "Cookie import"): writes the
// cookies of one source browser profile into the CefCookieManager of a cmux
// profile's request context. The cookie values pass through memory only;
// nothing here logs them. A cookie the profile already holds with a later
// creation time than the source's is left as it is (cookie_import_freshness.h).
// Replies once with the number written, the number the cookie store rejected
// and the number kept because cmux's was newer.

#include <atomic>
#include <cstdlib>

#include "cookie_import_freshness.h"
#include "cookie_import_routing.h"
#include "include/cef_cookie.h"
#include "include/cef_parser.h"
#include "include/cef_request_context.h"
#include "shim_internal.h"

using namespace cmux_shim;

namespace {

// Counts SetCookie results; replies when the last callback ran (CEF calls
// every callback on the UI thread).
class CookieTally : public CefBaseRefCounted {
 public:
  CookieTally(int reply, int expected) : reply_(reply), remaining_(expected) {}
  void Done(bool ok) {
    if (ok) {
      ++written_;
    } else {
      ++rejected_;
    }
    if (--remaining_ == 0) Finish();
  }
  // cmux holds a newer copy of this cookie: nothing is written.
  void Kept() {
    ++kept_;
    if (--remaining_ == 0) Finish();
  }
  void Finish() {
    if (finished_) return;
    finished_ = true;
    Emit(CMUX_SHIM_REPLY, 0, reply_, written_, 0,
         "{\"written\":" + std::to_string(written_) + ",\"rejected\":" + std::to_string(rejected_) +
         ",\"kept\":" + std::to_string(kept_) + "}");
  }

 private:
  int reply_;
  int remaining_;
  int written_ = 0;
  int rejected_ = 0;
  int kept_ = 0;
  bool finished_ = false;
  IMPLEMENT_REFCOUNTING(CookieTally);
};

class SetReply : public CefSetCookieCallback {
 public:
  explicit SetReply(CefRefPtr<CookieTally> tally) : tally_(tally) {}
  void OnComplete(bool success) override { tally_->Done(success); }

 private:
  CefRefPtr<CookieTally> tally_;
  IMPLEMENT_REFCOUNTING(SetReply);
};

void PartitionedSetDone(void* ctx, int ok) {
  auto* tally = static_cast<CookieTally*>(ctx);
  if (!tally) return;
  tally->Done(ok != 0);
  tally->Release();
}

int64_t Microseconds(CefRefPtr<CefDictionaryValue> entry, const char* key) {
  // Sent as strings: Chromium microseconds since 1601 exceed a double's 53 bits.
  if (!entry->HasKey(key)) return 0;
  return std::strtoll(entry->GetString(key).ToString().c_str(), nullptr, 10);
}

// Runs once the context's cookie storage is initialized.
class WriteWhenReady : public CefCompletionCallback {
 public:
  WriteWhenReady(CefRefPtr<CefRequestContext> context,
                 std::string profile_cache_path,
                 CefRefPtr<CefListValue> list,
                 int reply)
      : context_(context),
        profile_cache_path_(std::move(profile_cache_path)),
        list_(list),
        reply_(reply) {}

  void OnComplete() override;  // after HeldCookies

  void Write(CefRefPtr<CefCookieManager> manager, const DestinationCookies& held) {
    const int count = static_cast<int>(list_->GetSize());
    CefRefPtr<CookieTally> tally = new CookieTally(reply_, count);
    if (!manager || count == 0) {
      for (int i = 0; manager == nullptr && i < count; ++i) tally->Done(false);
      tally->Finish();
      return;
    }
    const auto set_partitioned =
        fork_api().version >= kSecurityParityApiVersion ? fork_api().set_partitioned_cookie : nullptr;
    for (int i = 0; i < count; ++i) {
      CefRefPtr<CefDictionaryValue> entry = list_->GetDictionary(i);
      if (!entry) {
        tally->Done(false);
        continue;
      }
      std::string partition_site;
      if (entry->HasKey("partition_top_level_site")) {
        const CefValueType part_type = entry->GetType("partition_top_level_site");
        if (part_type == VTYPE_STRING) {
          partition_site = entry->GetString("partition_top_level_site").ToString();
        } else if (part_type != VTYPE_NULL) {
          // Non-string, non-null partition key must fail closed rather than downgrade to unpartitioned.
          tally->Done(false);
          continue;
        }
      }
      const bool secure = entry->GetBool("secure");
      const CookieImportRoute route =
          DecideCookieImportRoute(partition_site, set_partitioned != nullptr, secure);
      if (route == CookieImportRoute::kRejectFailClosed) {
        tally->Done(false);
        continue;
      }
      if (route == CookieImportRoute::kPartitioned) {
        const std::string url = entry->GetString("url").ToString();
        const std::string name = entry->GetString("name").ToString();
        const std::string value = entry->GetString("value").ToString();
        const std::string domain = entry->GetString("domain").ToString();
        const std::string path = entry->GetString("path").ToString();
        if (HasEmbeddedNul(url) || HasEmbeddedNul(name) || HasEmbeddedNul(value) ||
            HasEmbeddedNul(domain) || HasEmbeddedNul(path)) {
          tally->Done(false);
          continue;
        }
        int has_cross_site = 1;  // fail-closed conservative cross-site default if omitted
        if (entry->HasKey("has_cross_site_ancestor")) {
          if (entry->GetType("has_cross_site_ancestor") != VTYPE_BOOL) {
            tally->Done(false);
            continue;
          }
          has_cross_site = entry->GetBool("has_cross_site_ancestor") ? 1 : 0;
        }
        const int httponly = entry->GetBool("httponly") ? 1 : 0;
        const int same_site = SanitizeCookieSameSite(entry->GetInt("same_site"));
        const int has_expires = entry->GetBool("has_expires") ? 1 : 0;
        const int64_t expires = Microseconds(entry, "expires");
        tally->AddRef();
        const int dispatched = set_partitioned(
            profile_cache_path_.c_str(), url.c_str(), name.c_str(), value.c_str(),
            domain.c_str(), path.c_str(), secure ? 1 : 0, httponly, same_site,
            static_cast<int>(CEF_COOKIE_PRIORITY_MEDIUM), has_expires, expires,
            partition_site.c_str(), has_cross_site, &PartitionedSetDone, tally.get());
        if (!dispatched) {
          tally->Release();
          tally->Done(false);
        }
        continue;
      }
      // Partitioned writes above are not compared: CEF lists no partition key.
      if (held.KeepsNewer(entry->GetString("name").ToString(), entry->GetString("domain").ToString(),
                          entry->GetString("path").ToString(), Microseconds(entry, "creation"))) {
        tally->Kept();
        continue;
      }
      CefCookie cookie;
      CefString(&cookie.name) = entry->GetString("name");
      CefString(&cookie.value) = entry->GetString("value");
      CefString(&cookie.domain) = entry->GetString("domain");
      CefString(&cookie.path) = entry->GetString("path");
      cookie.secure = secure;
      cookie.httponly = entry->GetBool("httponly");
      cookie.same_site = static_cast<cef_cookie_same_site_t>(entry->GetInt("same_site"));
      cookie.creation.val = Microseconds(entry, "creation");
      cookie.last_access.val = Microseconds(entry, "last_access");
      cookie.has_expires = entry->GetBool("has_expires");
      cookie.expires.val = Microseconds(entry, "expires");
      // SetCookie returns false (and never calls back) for an invalid URL.
      if (!manager->SetCookie(entry->GetString("url"), cookie, new SetReply(tally))) tally->Done(false);
    }
  }

 private:
  CefRefPtr<CefRequestContext> context_;
  std::string profile_cache_path_;
  CefRefPtr<CefListValue> list_;
  int reply_;
  IMPLEMENT_REFCOUNTING(WriteWhenReady);
};

// Collects the profile's cookies of the import's sites (CEF calls Visit on the
// UI thread), then writes once: at the last cookie, or when CEF releases the
// visitor without one (an empty store), or at once when the visit did not start.
class HeldCookies : public CefCookieVisitor {
 public:
  HeldCookies(CefRefPtr<WriteWhenReady> writer, CefRefPtr<CefCookieManager> manager, DestinationCookies held)
      : writer_(writer), manager_(manager), held_(std::move(held)) {}
  ~HeldCookies() override { Finish(); }

  bool Visit(const CefCookie& cookie, int count, int total, bool& delete_cookie) override {
    delete_cookie = false;
    held_.Add(CefString(&cookie.name).ToString(), CefString(&cookie.domain).ToString(),
              CefString(&cookie.path).ToString(), cookie.creation.val);
    if (count + 1 >= total) Finish();
    return true;
  }

  void Finish() {
    if (!writer_) return;
    CefRefPtr<WriteWhenReady> writer = writer_;
    writer_ = nullptr;
    writer->Write(manager_, held_);
  }

 private:
  CefRefPtr<WriteWhenReady> writer_;
  CefRefPtr<CefCookieManager> manager_;
  DestinationCookies held_;
  IMPLEMENT_REFCOUNTING(HeldCookies);
};

void WriteWhenReady::OnComplete() {
  CefRefPtr<CefCookieManager> manager = context_->GetCookieManager(nullptr);
  if (!manager || list_->GetSize() == 0) {
    Write(manager, DestinationCookies({}));
    return;
  }
  // What the profile holds for the import's sites first: a cookie set in cmux
  // after the source's copy is never replaced by it.
  std::unordered_set<std::string> sites;
  for (size_t i = 0; i < list_->GetSize(); ++i) {
    CefRefPtr<CefDictionaryValue> entry = list_->GetDictionary(i);
    if (entry) sites.insert(CookieSite(entry->GetString("domain").ToString()));
  }
  CefRefPtr<HeldCookies> held = new HeldCookies(this, manager, DestinationCookies(std::move(sites)));
  if (!manager->VisitAllCookies(held)) held->Finish();
}

}  // namespace

extern "C" {

int cmux_shim_import_cookies(const char* profile_cache_path, int reply, const char* json) {
  if (!profile_cache_path || !*profile_cache_path || IsOffTheRecordKey(profile_cache_path) || !json) return 0;
  CefRefPtr<CefValue> parsed = CefParseJSON(json, JSON_PARSER_RFC);
  if (!parsed || parsed->GetType() != VTYPE_LIST) return 0;
  CefRefPtr<CefRequestContext> context = RequestContextFor(profile_cache_path);
  if (!context) return 0;
  // The callback runs after the profile's cookie store has loaded, also for
  // a profile no tab has opened yet in this launch.
  context->GetCookieManager(new WriteWhenReady(context, profile_cache_path, parsed->GetList(), reply));
  return 1;
}

}  // extern "C"
