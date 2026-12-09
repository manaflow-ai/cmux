// Site state for Page Info through CEF's own API (ABI 3): content settings of
// the browser's request context (Chromium's HostContentSettingsMap, the
// store Chromium's Page Info edits), the context's cookie manager, and the
// visible navigation entry's SSL status, and clearing the context's
// certificate error decisions (Page Info "Turn on warnings"), and tab
// favicons downloaded through the tab's own request context.

#include <cstdlib>
#include <cstring>

#include "include/cef_callback.h"
#include "include/cef_browser.h"
#include "include/cef_image.h"
#include "include/cef_cookie.h"
#include "include/cef_parser.h"
#include "include/cef_ssl_status.h"
#include "include/cef_task.h"
#include "include/cef_urlrequest.h"
#include "include/cef_x509_certificate.h"
#include "shim_internal.h"

using namespace cmux_shim;

namespace {

struct ContentType {
  const char* name;
  cef_content_setting_types_t type;
};

// Names are SitePermissionKind raw values on the Swift side.
constexpr ContentType kContentTypes[] = {
    {"location", CEF_CONTENT_SETTING_TYPE_GEOLOCATION},
    {"camera", CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_CAMERA},
    {"microphone", CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_MIC},
    {"notifications", CEF_CONTENT_SETTING_TYPE_NOTIFICATIONS},
    {"javascript", CEF_CONTENT_SETTING_TYPE_JAVASCRIPT},
    {"images", CEF_CONTENT_SETTING_TYPE_IMAGES},
    {"popups", CEF_CONTENT_SETTING_TYPE_POPUPS},
    {"sound", CEF_CONTENT_SETTING_TYPE_SOUND},
    {"automaticDownloads", CEF_CONTENT_SETTING_TYPE_AUTOMATIC_DOWNLOADS},
    {"midi", CEF_CONTENT_SETTING_TYPE_MIDI_SYSEX},
    {"usb", CEF_CONTENT_SETTING_TYPE_USB_GUARD},
    {"serial", CEF_CONTENT_SETTING_TYPE_SERIAL_GUARD},
    {"hid", CEF_CONTENT_SETTING_TYPE_HID_GUARD},
    {"clipboard", CEF_CONTENT_SETTING_TYPE_CLIPBOARD_READ_WRITE},
    {"sensors", CEF_CONTENT_SETTING_TYPE_SENSORS},
    {"bluetooth", CEF_CONTENT_SETTING_TYPE_BLUETOOTH_GUARD},
    {"fileEditing", CEF_CONTENT_SETTING_TYPE_FILE_SYSTEM_WRITE_GUARD},
    {"windowManagement", CEF_CONTENT_SETTING_TYPE_WINDOW_MANAGEMENT},
    {"localFonts", CEF_CONTENT_SETTING_TYPE_LOCAL_FONTS},
    {"insecureContent", CEF_CONTENT_SETTING_TYPE_MIXEDSCRIPT},
    {"backgroundSync", CEF_CONTENT_SETTING_TYPE_BACKGROUND_SYNC},
    {"autoPictureInPicture", CEF_CONTENT_SETTING_TYPE_AUTO_PICTURE_IN_PICTURE},
    {"thirdPartySignIn", CEF_CONTENT_SETTING_TYPE_FEDERATED_IDENTITY_API},
#if defined(CEF_API_VERSION_14500) && CEF_API_ADDED(14500)
    {"localNetwork", CEF_CONTENT_SETTING_TYPE_LOCAL_NETWORK},
    {"loopbackNetwork", CEF_CONTENT_SETTING_TYPE_LOOPBACK_NETWORK},
#elif defined(CEF_API_VERSION_13600) && CEF_API_ADDED(13600)
    {"localNetwork", CEF_CONTENT_SETTING_TYPE_LOCAL_NETWORK_ACCESS},
#endif
};

bool LookupType(const char* name, cef_content_setting_types_t* out) {
  if (!name) {
    return false;
  }
  for (const ContentType& entry : kContentTypes) {
    if (std::strcmp(entry.name, name) == 0) {
      *out = entry.type;
      return true;
    }
  }
  return false;
}

CefRefPtr<CefRequestContext> ContextOf(int browser_id) {
  CefRefPtr<CefBrowser> browser = BrowserById(browser_id);
  return browser ? browser->GetHost()->GetRequestContext() : nullptr;
}

char* Owned(const std::string& text) {
  char* out = static_cast<char*>(std::malloc(text.size() + 1));
  if (out) {
    std::memcpy(out, text.c_str(), text.size() + 1);
  }
  return out;
}

void EmitOnUI(int browser_id, int reply, int64_t a, const std::string& json) {
  class EmitTask : public CefTask {
   public:
    EmitTask(int browser_id, int reply, int64_t a, std::string json)
        : browser_id_(browser_id), reply_(reply), a_(a), json_(std::move(json)) {}
    void Execute() override { Emit(CMUX_SHIM_REPLY, browser_id_, reply_, a_, 0, json_); }

   private:
    int browser_id_;
    int reply_;
    int64_t a_;
    std::string json_;
    IMPLEMENT_REFCOUNTING(EmitTask);
  };
  if (CefCurrentlyOn(TID_UI)) {
    Emit(CMUX_SHIM_REPLY, browser_id, reply, a, 0, json);
  } else {
    CefPostTask(TID_UI, new EmitTask(browser_id, reply, a, json));
  }
}

// Collects every cookie and replies with [{name, domain, path}] when CEF
// releases the visitor (after the last cookie, or at once when none).
class CookieCollector : public CefCookieVisitor {
 public:
  CookieCollector(int browser_id, int reply) : browser_id_(browser_id), reply_(reply), list_(CefListValue::Create()) {}
  ~CookieCollector() override {
    CefRefPtr<CefValue> value = CefValue::Create();
    value->SetList(list_);
    EmitOnUI(browser_id_, reply_, 1, CefWriteJSON(value, JSON_WRITER_DEFAULT).ToString());
  }

  bool Visit(const CefCookie& cookie, int count, int total, bool& delete_cookie) override {
    CefRefPtr<CefDictionaryValue> entry = CefDictionaryValue::Create();
    entry->SetString("name", CefString(&cookie.name));
    entry->SetString("domain", CefString(&cookie.domain));
    entry->SetString("path", CefString(&cookie.path));
    list_->SetDictionary(list_->GetSize(), entry);
    delete_cookie = false;
    return true;
  }

 private:
  int browser_id_;
  int reply_;
  CefRefPtr<CefListValue> list_;
  IMPLEMENT_REFCOUNTING(CookieCollector);
};

class DeleteReply : public CefDeleteCookiesCallback {
 public:
  DeleteReply(int browser_id, int reply) : browser_id_(browser_id), reply_(reply) {}
  void OnComplete(int num_deleted) override { EmitOnUI(browser_id_, reply_, num_deleted, "[]"); }

 private:
  int browser_id_;
  int reply_;
  IMPLEMENT_REFCOUNTING(DeleteReply);
};

// Clears the certificate decisions, then closes the connections (CEF asks
// for both: a kept connection would skip the next verification), then
// replies. One callback object per step; `context_` is set for the first.
class ClearCertificatesReply : public CefCompletionCallback {
 public:
  ClearCertificatesReply(CefRefPtr<CefRequestContext> context, int browser_id, int reply)
      : context_(context), browser_id_(browser_id), reply_(reply) {}

  void OnComplete() override {
    if (context_) {
      CefRefPtr<CefRequestContext> context = context_;
      context_ = nullptr;
      context->CloseAllConnections(new ClearCertificatesReply(nullptr, browser_id_, reply_));
      return;
    }
    EmitOnUI(browser_id_, reply_, 1, "[]");
  }

 private:
  CefRefPtr<CefRequestContext> context_;
  int browser_id_;
  int reply_;
  IMPLEMENT_REFCOUNTING(ClearCertificatesReply);
};

std::string Base64(CefRefPtr<CefBinaryValue> der) {
  if (!der || der->GetSize() == 0) {
    return std::string();
  }
  std::string bytes(der->GetSize(), '\0');
  der->GetData(bytes.data(), bytes.size(), 0);
  return CefBase64Encode(bytes.data(), bytes.size()).ToString();
}

// A favicon CefBrowserHost::DownloadImage fetched: REPLY a = HTTP status,
// s1 = the 1x representation as base64 PNG ("" when none decoded).
class FaviconReply : public CefDownloadImageCallback {
 public:
  FaviconReply(int browser_id, int reply) : browser_id_(browser_id), reply_(reply) {}

  void OnDownloadImageFinished(const CefString& image_url, int http_status_code, CefRefPtr<CefImage> image) override {
    std::string png;
    int width = 0;
    int height = 0;
    CefRefPtr<CefBinaryValue> data = image && !image->IsEmpty() ? image->GetAsPNG(1.0f, true, width, height) : nullptr;
    if (data && data->GetSize() > 0) {
      std::string bytes(data->GetSize(), '\0');
      data->GetData(bytes.data(), bytes.size(), 0);
      png = CefBase64Encode(bytes.data(), bytes.size()).ToString();
    }
    EmitOnUI(browser_id_, reply_, http_status_code, png);
  }

 private:
  int browser_id_;
  int reply_;
  IMPLEMENT_REFCOUNTING(FaviconReply);
};

// Collects one profile fetch's body (at most max_bytes) and replies once:
// a = HTTP status (0 on a network failure or an oversize body), s1 = base64 body.
class ProfileFetchReply : public CefURLRequestClient {
 public:
  ProfileFetchReply(int browser_id, int reply, size_t max_bytes)
      : browser_id_(browser_id), reply_(reply), max_bytes_(max_bytes) {}

  void OnRequestComplete(CefRefPtr<CefURLRequest> request) override {
    CefRefPtr<CefResponse> response = request->GetResponse();
    const bool ok = request->GetRequestStatus() == UR_SUCCESS && !oversize_;
    const int status = ok && response ? response->GetStatus() : 0;
    std::string encoded = ok && !body_.empty() ? CefBase64Encode(body_.data(), body_.size()).ToString() : "";
    body_.clear();
    EmitOnUI(browser_id_, reply_, status, encoded);
  }
  void OnUploadProgress(CefRefPtr<CefURLRequest>, int64_t, int64_t) override {}
  void OnDownloadProgress(CefRefPtr<CefURLRequest>, int64_t, int64_t) override {}
  void OnDownloadData(CefRefPtr<CefURLRequest> request, const void* data, size_t length) override {
    if (oversize_) return;
    if (body_.size() + length > max_bytes_) {
      oversize_ = true;
      body_.clear();
      request->Cancel();
      return;
    }
    body_.append(static_cast<const char*>(data), length);
  }
  bool GetAuthCredentials(bool, const CefString&, int, const CefString&, const CefString&,
                          CefRefPtr<CefAuthCallback>) override {
    return false;  // never answer a password prompt
  }

 private:
  int browser_id_;
  int reply_;
  size_t max_bytes_;
  bool oversize_ = false;
  std::string body_;
  IMPLEMENT_REFCOUNTING(ProfileFetchReply);
};

}  // namespace

namespace {

struct PendingProceed {
  std::string host;
  int code;
  CertificateProceed mode;
};

// Proceeds the host asked for, one per browser (UI thread). A browser's
// entry is replaced by its next Proceed, taken by its next certificate
// error on that host with that code, or dropped by its next main-frame
// load start or error.
std::map<int, PendingProceed>& CertificateProceeds() {
  static auto* proceeds = new std::map<int, PendingProceed>();
  return *proceeds;
}

struct AnsweredCertificate {
  int code;
  bool chromium_interstitial;
};

// The browser's last certificate error and its answer (UI thread).
std::map<int, AnsweredCertificate>& AnsweredCertificates() {
  static auto* answered = new std::map<int, AnsweredCertificate>();
  return *answered;
}

// Chromium's names (net_error_list.h) for the errors cmux lets a person
// proceed past; others show their number.
const char* CertificateErrorName(int code) {
  switch (code) {
    case -200: return "net::ERR_CERT_COMMON_NAME_INVALID";
    case -201: return "net::ERR_CERT_DATE_INVALID";
    case -202: return "net::ERR_CERT_AUTHORITY_INVALID";
    default: return "";
  }
}

}  // namespace

namespace cmux_shim {

CertificateProceed TakeCertificateProceed(int browser_id, const std::string& host, int code) {
  auto it = CertificateProceeds().find(browser_id);
  if (it == CertificateProceeds().end() || it->second.host != host || it->second.code != code) {
    return CertificateProceed::kNone;
  }
  const CertificateProceed mode = it->second.mode;
  CertificateProceeds().erase(it);
  return mode;
}

void NoteCertificateError(int browser_id, int code, bool chromium_interstitial) {
  AnsweredCertificates()[browser_id] = {code, chromium_interstitial};
}

int CertificateLoadError(int browser_id, int code, std::string* text, bool* chromium_interstitial) {
  *chromium_interstitial = false;
  auto it = AnsweredCertificates().find(browser_id);
  if (it != AnsweredCertificates().end()) {
    if (!it->second.chromium_interstitial && code == -3) {  // ERR_ABORTED
      code = it->second.code;
      *text = CertificateErrorName(code);
    }
    *chromium_interstitial = it->second.chromium_interstitial && code == it->second.code;
  }
  ForgetCertificateState(browser_id);
  return code;
}

void ForgetCertificateState(int browser_id) {
  CertificateProceeds().erase(browser_id);
  AnsweredCertificates().erase(browser_id);
}

}  // namespace cmux_shim

extern "C" {

int cmux_shim_content_setting(int browser_id, const char* url, const char* type) {
  cef_content_setting_types_t content_type;
  CefRefPtr<CefRequestContext> context = ContextOf(browser_id);
  if (!context || !LookupType(type, &content_type)) {
    return -1;
  }
  CefString target(url ? url : "");
  return context->GetContentSetting(target, target, content_type);
}

int cmux_shim_set_content_setting(int browser_id, const char* url, const char* type, int value) {
  cef_content_setting_types_t content_type;
  CefRefPtr<CefRequestContext> context = ContextOf(browser_id);
  if (!context || !url || !LookupType(type, &content_type) || value < 0 ||
      value >= CEF_CONTENT_SETTING_VALUE_NUM_VALUES) {
    return 0;
  }
  // "" sets the profile default (CEF ignores it for an incognito context).
  CefString target(url);
  auto setting = static_cast<cef_content_setting_values_t>(value);
  // Pages' location from the helper (shim_location.mm): Chromium keeps no Allow of it (the fork's
  // grants-once), so cmux's Allow, kept in cmux's site store, answers each of Chromium's prompts and the
  // shim opens the site's session with that answer's consent. An Allow written here would let pages skip
  // both, and get only the worker's denials; it only lifts a Block, to Ask.
  if (content_type == CEF_CONTENT_SETTING_TYPE_GEOLOCATION && setting == CEF_CONTENT_SETTING_VALUE_ALLOW &&
      LocationInHelper()) {
    if (context->GetContentSetting(target, target, content_type) != CEF_CONTENT_SETTING_VALUE_BLOCK) return 1;
    setting = CEF_CONTENT_SETTING_VALUE_DEFAULT;
  }
  context->SetContentSetting(target, target, content_type, setting);
  return 1;
}

int cmux_shim_visit_cookies(int browser_id, int reply) {
  CefRefPtr<CefRequestContext> context = ContextOf(browser_id);
  CefRefPtr<CefCookieManager> manager = context ? context->GetCookieManager(nullptr) : nullptr;
  return manager && manager->VisitAllCookies(new CookieCollector(browser_id, reply)) ? 1 : 0;
}

int cmux_shim_delete_cookies(int browser_id, int reply, const char* url, const char* name) {
  CefRefPtr<CefRequestContext> context = ContextOf(browser_id);
  CefRefPtr<CefCookieManager> manager = context ? context->GetCookieManager(nullptr) : nullptr;
  if (!manager || !url || !*url) {
    return 0;
  }
  return manager->DeleteCookies(url, name ? name : "", new DeleteReply(browser_id, reply)) ? 1 : 0;
}

int cmux_shim_download_favicon(int browser_id, int reply, const char* url, int max_size) {
  CefRefPtr<CefBrowser> browser = BrowserById(browser_id);
  if (!browser || !url || !*url || max_size <= 0) {
    return 0;
  }
  // As a favicon (Chromium's favicon request flags), from the cache when it
  // has the icon, in the tab's request context: its cookies and profile.
  browser->GetHost()->DownloadImage(url, true, static_cast<uint32_t>(max_size), false, new FaviconReply(browser_id, reply));
  return 1;
}

int cmux_shim_profile_fetch(int browser_id, int reply, const char* url, int max_bytes) {
  CefRefPtr<CefRequestContext> context = ContextOf(browser_id);
  if (!context || !url || std::strncmp(url, "https://", 8) != 0 || max_bytes <= 0) {
    return 0;
  }
  CefRefPtr<CefRequest> request = CefRequest::Create();
  request->SetURL(url);
  request->SetMethod("GET");
  // First party for its own URL: the profile's cookies for that site, as a
  // top-level visit would send them; nothing from the tab's page.
  request->SetFirstPartyForCookies(url);
  request->SetFlags(UR_FLAG_ALLOW_STORED_CREDENTIALS | UR_FLAG_SKIP_CACHE | UR_FLAG_STOP_ON_REDIRECT |
                    UR_FLAG_NO_RETRY_ON_5XX);
  CefURLRequest::Create(request, new ProfileFetchReply(browser_id, reply, static_cast<size_t>(max_bytes)), context);
  return 1;
}

int cmux_shim_certificate_proceed(int browser_id, const char* host, int code, int chromium_decides) {
  if (!BrowserById(browser_id) || !host || !*host) {
    return 0;
  }
  CertificateProceeds()[browser_id] = {host, code,
                                       chromium_decides ? CertificateProceed::kChromium : CertificateProceed::kContinue};
  return 1;
}

int cmux_shim_clear_certificate_exceptions(int browser_id, int reply) {
  CefRefPtr<CefRequestContext> context = ContextOf(browser_id);
  if (!context) {
    return 0;
  }
  context->ClearCertificateExceptions(new ClearCertificatesReply(context, browser_id, reply));
  return 1;
}

char* cmux_shim_ssl_status(int browser_id) {
  CefRefPtr<CefBrowser> browser = BrowserById(browser_id);
  CefRefPtr<CefNavigationEntry> entry = browser ? browser->GetHost()->GetVisibleNavigationEntry() : nullptr;
  CefRefPtr<CefSSLStatus> status = entry ? entry->GetSSLStatus() : nullptr;
  if (!status) {
    return nullptr;
  }
  CefRefPtr<CefDictionaryValue> result = CefDictionaryValue::Create();
  result->SetBool("secure", status->IsSecureConnection());
  result->SetInt("certStatus", status->GetCertStatus());
  result->SetInt("contentStatus", status->GetContentStatus());
  result->SetInt("sslVersion", status->GetSSLVersion());
  result->SetString("url", entry->GetURL());
  CefRefPtr<CefListValue> chain = CefListValue::Create();
  if (CefRefPtr<CefX509Certificate> certificate = status->GetX509Certificate()) {
    chain->SetString(0, Base64(certificate->GetDEREncoded()));
    CefX509Certificate::IssuerChainBinaryList issuers;
    certificate->GetDEREncodedIssuerChain(issuers);
    for (const CefRefPtr<CefBinaryValue>& issuer : issuers) {
      chain->SetString(chain->GetSize(), Base64(issuer));
    }
  }
  result->SetList("chain", chain);
  CefRefPtr<CefValue> value = CefValue::Create();
  value->SetDictionary(result);
  return Owned(CefWriteJSON(value, JSON_WRITER_DEFAULT).ToString());
}

void cmux_shim_free_owned(char* s) {
  std::free(s);
}

}  // extern "C"
