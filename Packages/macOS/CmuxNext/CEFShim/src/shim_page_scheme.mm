// cmux-page://<id>/ app pages served from a folder (cmux_shim_page_scheme_add).
// The scheme itself is registered in every process at startup
// (page_scheme_registration.h). Each id gets its own scheme handler factory
// for the domain <id>, on the global context and on every request context
// the shim creates (each profile keeps its own factories). The path rules
// live in cmux_page_path.h, the packed copies' in cmux_page_packed.h
// (scripts/cmux-next/test-cmux-page-path-cpp.sh).

#include <algorithm>
#include <atomic>
#include <cstring>
#include <functional>
#include <mutex>

#include "cmux_page_packed.h"
#include "cmux_page_path.h"
#include "include/cef_parser.h"
#include "include/cef_resource_handler.h"
#include "include/cef_scheme.h"
#include "include/cef_task.h"
#include "include/wrapper/cef_stream_resource_handler.h"
#include "shim_internal.h"

namespace cmux_shim {

namespace {

// One request for a dynamic path (IsDynamicPagePath), answered by the page
// host: Open emits CMUX_SHIM_PAGE_RESOURCE on the UI thread and waits for
// cmux_shim_page_resource_respond(token, ...). CEF calls the handler's
// methods in sequence on its IO sequence; Respond runs on the main thread,
// so the answer and the waiting callback are guarded by mutex_. A media
// chunk shorter than the rest of its file goes to Chromium as the rest of
// the file (PageRangedStream): Read asks the page host for each next chunk,
// under a token of its own, and Chunk hands it to the waiting read.
class DynamicResource : public CefResourceHandler {
 public:
  DynamicResource(int token, int browser_id, std::string url, std::string csp,
                  std::vector<std::pair<std::string, std::string>> extra_headers = {})
      : token_(token), browser_id_(browser_id), url_(std::move(url)), csp_(std::move(csp)),
        extra_headers_(std::move(extra_headers)) {}

  bool Open(CefRefPtr<CefRequest>, bool& handle_request, CefRefPtr<CefCallback> callback) override;
  void GetResponseHeaders(CefRefPtr<CefResponse> response, int64_t& response_length, CefString&) override {
    std::lock_guard<std::mutex> lock(mutex_);
    response->SetStatus(status_);
    response->SetStatusText(PageStatusText(status_));
    response->SetMimeType(mime_);
    if (!charset_.empty()) response->SetCharset(charset_);
    CefResponse::HeaderMap headers;
    // A live page file (cmux_shim_page_scheme_set_live) carries the policy the page host chose for
    // it (a dev server's adds its HMR socket); every other answer keeps the page's own.
    for (auto& [name, value] : PageResponseHeaders(answer_csp_.empty() ? csp_ : answer_csp_)) headers.emplace(name, value);
    for (auto& [name, value] : range_headers_) headers.emplace(name, value);
    for (auto& [name, value] : extra_headers_) headers.emplace(name, value);
    headers.emplace("Cache-Control", "no-store");
    response->SetHeaderMap(headers);
    response_length = streaming_ ? stream_.length : static_cast<int64_t>(body_.size());
  }
  bool Read(void* data_out, int bytes_to_read, int& bytes_read, CefRefPtr<CefResourceReadCallback> callback) override;
  // CEF skips a Range request's answer to its first byte before reading it (PlanPageSkip): a 206
  // that starts at that byte is already there; any other answer fails the skip, as before.
  bool Skip(int64_t bytes_to_skip, int64_t& bytes_skipped, CefRefPtr<CefResourceSkipCallback>) override {
    std::lock_guard<std::mutex> lock(mutex_);
    const int64_t skipped = PlanPageSkip(status_, range_headers_, bytes_to_skip);
    bytes_skipped = skipped > 0 ? skipped : -2;  // net::ERR_FAILED
    return skipped > 0;
  }
  void Cancel() override;

  // The page host's answer to `token` (main thread): the request's own, or the next chunk a
  // stream asked for. False when that request already ended or was answered.
  bool Answer(int token, int status, std::string mime, std::string body, std::string range_headers = "",
              std::string csp = "") {
    if (token != token_) return Chunk(token, std::move(body), status, range_headers);
    return Respond(status, std::move(mime), std::move(body), std::move(range_headers), std::move(csp));
  }

  // The page host's answer (main thread). False when the request already
  // ended (cancelled) or was answered.
  bool Respond(int status, std::string mime, std::string body, std::string range_headers = "", std::string csp = "") {
    CefRefPtr<CefCallback> callback;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (answered_ || !callback_) return false;
      answered_ = true;
      status_ = status;
      SplitPageMimeType(mime, &mime_, &charset_);
      if (mime_.empty()) mime_ = "application/octet-stream";
      body_ = std::move(body);
      range_headers_ = PageRangeHeaders(range_headers);
      answer_csp_ = PageHeaderValue(csp);
      if (PlanRangedStream(range_, status_, range_headers_, static_cast<int64_t>(body_.size()), &stream_)) {
        streaming_ = true;
        range_headers_ = stream_.headers;
      }
      callback = callback_;
      callback_ = nullptr;
    }
    callback->Continue();
    return true;
  }

  int browser_id() const { return browser_id_; }
  const std::string& url() const { return url_; }

  // The next chunk of a stream (main thread), handed to the read that waits for it; a chunk that
  // is not the next part of the same file fails the response.
  bool Chunk(int token, std::string body, int status, const std::string& range_headers) {
    CefRefPtr<CefResourceReadCallback> callback;
    int delivered = 0;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (!read_callback_ || token != chunk_token_) return false;
      callback = read_callback_;
      read_callback_ = nullptr;
      chunk_token_ = 0;
      if (!AcceptRangedChunk(&stream_, status, PageRangeHeaders(range_headers), static_cast<int64_t>(body.size()))) {
        failed_ = true;
        delivered = -2;  // net::ERR_FAILED
      } else {
        body_ = std::move(body);
        const size_t count = std::min(body_.size(), static_cast<size_t>(std::max(read_want_, 0)));
        memcpy(read_out_, body_.data(), count);
        offset_ = count;
        delivered = static_cast<int>(count);
      }
      read_out_ = nullptr;
    }
    callback->Continue(delivered);
    return true;
  }

 private:
  const int token_;
  const int browser_id_;
  const std::string url_;
  const std::string csp_;
  // The own-renderer headers of an agent chat response (OwnRendererHeaders).
  const std::vector<std::pair<std::string, std::string>> extra_headers_;
  std::mutex mutex_;
  CefRefPtr<CefCallback> callback_;
  bool answered_ = false;
  int status_ = 404;
  std::string mime_ = "text/plain";
  std::string charset_;
  std::string body_;
  std::vector<std::pair<std::string, std::string>> range_headers_;
  std::string answer_csp_;
  size_t offset_ = 0;
  // The request's Range header, and the stream its answer became (PlanRangedStream).
  std::string range_;
  bool streaming_ = false;
  bool failed_ = false;
  PageRangedStream stream_;
  // A read waiting for the next chunk: its buffer stays valid until read_callback_ runs.
  int chunk_token_ = 0;
  CefRefPtr<CefResourceReadCallback> read_callback_;
  char* read_out_ = nullptr;
  int read_want_ = 0;
  IMPLEMENT_REFCOUNTING(DynamicResource);
};

// Requests waiting for the page host, by token (any thread).
std::mutex& pending_mutex() {
  static std::mutex mutex;
  return mutex;
}
std::map<int, CefRefPtr<DynamicResource>>& pending() {
  static std::map<int, CefRefPtr<DynamicResource>> map;
  return map;
}
int NextToken() {
  static std::atomic<int> next{0};
  int token = ++next;
  if (token <= 0) {
    next = 1;
    token = 1;
  }
  return token;
}

class EmitResourceTask : public CefTask {
 public:
  EmitResourceTask(int token, int browser_id, std::string url, std::string range)
      : token_(token), browser_id_(browser_id), url_(std::move(url)), range_(std::move(range)) {}
  void Execute() override { Emit(CMUX_SHIM_PAGE_RESOURCE, browser_id_, token_, 0, 0, url_, range_); }

 private:
  const int token_;
  const int browser_id_;
  const std::string url_;
  const std::string range_;
  IMPLEMENT_REFCOUNTING(EmitResourceTask);
};

bool DynamicResource::Open(CefRefPtr<CefRequest> request, bool& handle_request, CefRefPtr<CefCallback> callback) {
  handle_request = false;
  // A <video> asks for one byte range at a time; the page host answers it (206).
  const std::string range = request ? request->GetHeaderByName("Range").ToString() : std::string();
  {
    std::lock_guard<std::mutex> lock(mutex_);
    callback_ = callback;
    range_ = range;
  }
  {
    std::lock_guard<std::mutex> lock(pending_mutex());
    pending()[token_] = this;
  }
  CefPostTask(TID_UI, new EmitResourceTask(token_, browser_id_, url_, range));
  return true;
}

bool DynamicResource::Read(void* data_out, int bytes_to_read, int& bytes_read,
                           CefRefPtr<CefResourceReadCallback> callback) {
  int token = 0;
  std::string range;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    const size_t left = body_.size() - offset_;
    const size_t count = std::min(left, static_cast<size_t>(std::max(bytes_to_read, 0)));
    if (count > 0) {
      memcpy(data_out, body_.data() + offset_, count);
      offset_ += count;
      bytes_read = static_cast<int>(count);
      return true;
    }
    if (failed_) {
      bytes_read = -2;  // net::ERR_FAILED
      return false;
    }
    if (!streaming_ || stream_.next >= stream_.total || bytes_to_read <= 0) {
      bytes_read = 0;
      return false;
    }
    // The rest of the file comes from the page host one chunk at a time, as the player reads.
    chunk_token_ = token = NextToken();
    range = PageRangedStreamNextRange(stream_);
    read_callback_ = callback;
    read_out_ = static_cast<char*>(data_out);
    read_want_ = bytes_to_read;
  }
  {
    std::lock_guard<std::mutex> lock(pending_mutex());
    pending()[token] = this;
  }
  CefPostTask(TID_UI, new EmitResourceTask(token, browser_id_, url_, range));
  bytes_read = 0;
  return true;
}

void DynamicResource::Cancel() {
  int chunk = 0;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    callback_ = nullptr;
    read_callback_ = nullptr;
    read_out_ = nullptr;
    chunk = chunk_token_;
    chunk_token_ = 0;
  }
  std::lock_guard<std::mutex> lock(pending_mutex());
  pending().erase(token_);
  if (chunk) pending().erase(chunk);
}

// Whether every request of a first-party page goes to the page host, as a dynamic path does
// (cmux_shim_page_scheme_set_live): the live web loop (web-dev.json) then serves page files from a
// dev server or an overlay folder instead of the folder fixed at registration. Read per request.
std::atomic<bool> g_live_pages{false};

// The browser whose agent chat document gets a renderer of its own (OwnRendererHeaders), set by the
// app on the main thread (cmux_shim_page_own_renderer); 0 for none. Read when a chat's top document
// is answered, after one UI turn (DeferredPageResource's `after_ui_turn`), so a browser the app
// named in the turn that created it is seen.
std::atomic<int> g_own_renderer_browser{0};

// Set by StopDeferredPageRequests, before CefShutdown.
std::atomic<bool> g_page_requests_stopping{false};

// A request from a top frame the browser side still reads as blank (JudgePageRequest's
// kWaitForFrame). On a busy launch a page's scripts and styles are asked for before CEF has the
// frame's committed URL; the frame object Create gets is often an early one that never learns
// it. This handler polls on TID_FILE_USER_BLOCKING (a file handler's Open blocks, so it must not
// run on the IO or UI thread) for the URL of the browser's top frame, 10-50 ms on
// cmux-lawrence-2 and at most kDeferredPageWaitMs, then `decide` makes the real handler (the
// file, or 403: DeferredPageRequestAllowed) and every call goes to that handler. No access is
// added: the top frame must be the page, and so must the request's own first party.
class DeferredPageResource : public CefResourceHandler {
 public:
  using Decide = std::function<CefRefPtr<CefResourceHandler>(const std::string& frame_url)>;
  static constexpr int kDeferredPageWaitMs = 5000;
  static constexpr int kDeferredPagePollMs = 10;

  // `wait_for_frame`: wait for the top frame's URL (kWaitForFrame). `after_ui_turn`: decide only after the
  // UI (main) thread finished the turn it is in, so what the app set in that turn is read
  // (g_own_renderer_browser: a chat's browser is named in the turn tab_add created it, while its
  // first request may already be on the IO thread).
  DeferredPageResource(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, Decide decide,
                       bool wait_for_frame = true, bool after_ui_turn = false)
      : browser_(browser), frame_(frame), decide_(std::move(decide)), wait_for_frame_(wait_for_frame),
        ui_turn_done_(!after_ui_turn) {}

  bool Open(CefRefPtr<CefRequest> request, bool& handle_request, CefRefPtr<CefCallback> callback) override {
    handle_request = false;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      request_ = request;
      callback_ = callback;
    }
    Poll();
    return true;
  }
  void GetResponseHeaders(CefRefPtr<CefResponse> response, int64_t& response_length, CefString& redirect) override {
    if (CefRefPtr<CefResourceHandler> inner = Inner()) return inner->GetResponseHeaders(response, response_length, redirect);
    response->SetStatus(403);
    response->SetStatusText(PageStatusText(403));
    response->SetMimeType("text/plain");
    response_length = 0;
  }
  bool Read(void* data_out, int bytes_to_read, int& bytes_read, CefRefPtr<CefResourceReadCallback> callback) override {
    if (CefRefPtr<CefResourceHandler> inner = Inner()) return inner->Read(data_out, bytes_to_read, bytes_read, callback);
    bytes_read = 0;
    return false;
  }
  bool Skip(int64_t bytes_to_skip, int64_t& bytes_skipped, CefRefPtr<CefResourceSkipCallback> callback) override {
    if (CefRefPtr<CefResourceHandler> inner = Inner()) return inner->Skip(bytes_to_skip, bytes_skipped, callback);
    bytes_skipped = -2;  // net::ERR_FAILED
    return false;
  }
  void Cancel() override {
    CefRefPtr<CefResourceHandler> inner;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      cancelled_ = true;
      callback_ = nullptr;
      inner = inner_;
    }
    if (inner) inner->Cancel();
  }

  // Judge once the frame's URL is known, else look again shortly (TID_FILE_USER_BLOCKING).
  void Poll() {
    // One UI turn first (UITurnTask comes back here on TID_FILE_USER_BLOCKING).
    if (!ui_turn_done_.load() && !g_page_requests_stopping.load() && CefPostTask(TID_UI, new UITurnTask(this))) return;
    std::string frame_url = CurrentFrameURL();
    const bool settled = !wait_for_frame_ || !browser_ || (!frame_url.empty() && frame_url != "about:blank") ||
                         waited_ms_ >= kDeferredPageWaitMs;
    // No new poll once the shim shuts CEF down (CefPostDelayedTask then crashes): judge now.
    if (!settled && !g_page_requests_stopping.load() &&
        CefPostDelayedTask(TID_FILE_USER_BLOCKING, new PollTask(this), kDeferredPagePollMs)) {
      waited_ms_ += kDeferredPagePollMs;
      return;
    }
    CefRefPtr<CefResourceHandler> inner = decide_(frame_url);
    CefRefPtr<CefRequest> request;
    CefRefPtr<CefCallback> callback;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (cancelled_) return;
      inner_ = inner;
      request = request_;
      callback = callback_;
    }
    bool handle_request = false;
    // The inner handler answers now (a file, a 403) or calls `callback` itself later (the page host).
    if (!inner->Open(request, handle_request, callback)) {
      callback->Cancel();
      return;
    }
    if (handle_request) callback->Continue();
  }

 private:
  class PollTask : public CefTask {
   public:
    explicit PollTask(CefRefPtr<DeferredPageResource> owner) : owner_(owner) {}
    void Execute() override { owner_->Poll(); }

   private:
    CefRefPtr<DeferredPageResource> owner_;
    IMPLEMENT_REFCOUNTING(PollTask);
  };

  class UITurnTask : public CefTask {
   public:
    explicit UITurnTask(CefRefPtr<DeferredPageResource> owner) : owner_(owner) {}
    void Execute() override {
      owner_->ui_turn_done_.store(true);
      if (!CefPostTask(TID_FILE_USER_BLOCKING, new PollTask(owner_))) owner_->Poll();
    }

   private:
    CefRefPtr<DeferredPageResource> owner_;
    IMPLEMENT_REFCOUNTING(UITurnTask);
  };

  // The URL the browser now has for the requesting top frame: CEF's current frame of its id, else
  // the browser's main frame (the object Create got is often an early frame that never learns the
  // URL, and its id can be gone once the document commits).
  std::string CurrentFrameURL() {
    if (!browser_) return frame_->IsValid() ? frame_->GetURL().ToString() : std::string();
    const CefString id = frame_->GetIdentifier();
    CefRefPtr<CefFrame> current = id.empty() ? nullptr : browser_->GetFrameByIdentifier(id);
    if (!current || !current->IsValid()) current = browser_->GetMainFrame();
    return current && current->IsValid() ? current->GetURL().ToString() : std::string();
  }

  CefRefPtr<CefResourceHandler> Inner() {
    std::lock_guard<std::mutex> lock(mutex_);
    return inner_;
  }

  const CefRefPtr<CefBrowser> browser_;
  const CefRefPtr<CefFrame> frame_;
  const Decide decide_;
  const bool wait_for_frame_;
  std::atomic<bool> ui_turn_done_;
  int waited_ms_ = 0;  // Poll only; its calls never overlap
  std::mutex mutex_;
  CefRefPtr<CefRequest> request_;
  CefRefPtr<CefCallback> callback_;
  CefRefPtr<CefResourceHandler> inner_;
  bool cancelled_ = false;
  IMPLEMENT_REFCOUNTING(DeferredPageResource);
};

// A file the folder holds only packed (`<name>.deflate`, cmux_page_packed.h; CMUX-570): Open reads and
// inflates it in memory. CEF calls Open and Read off the UI and IO threads, where a file read may
// block (as CefStreamResourceHandler's file reads do); the viewers' first open inflates about 1.6 MB
// into 5.6 MB this way. A copy that does not inflate is a 404, as a missing file is.
class PackedFileResource : public CefResourceHandler {
 public:
  PackedFileResource(std::string packed, std::string mime, CefResponse::HeaderMap headers)
      : packed_(std::move(packed)), mime_(std::move(mime)), headers_(std::move(headers)) {}

  bool Open(CefRefPtr<CefRequest>, bool& handle_request, CefRefPtr<CefCallback>) override {
    handle_request = true;
    if (!ReadPackedPage(packed_, &body_)) {
      body_ = "Not Found";
      status_ = 404;
      mime_ = "text/plain";
    }
    return true;
  }
  void GetResponseHeaders(CefRefPtr<CefResponse> response, int64_t& response_length, CefString&) override {
    response->SetStatus(status_);
    response->SetStatusText(PageStatusText(status_));
    response->SetMimeType(mime_);
    response->SetHeaderMap(headers_);
    response_length = static_cast<int64_t>(body_.size());
  }
  bool Read(void* data_out, int bytes_to_read, int& bytes_read, CefRefPtr<CefResourceReadCallback>) override {
    const size_t count = std::min(body_.size() - offset_, static_cast<size_t>(std::max(bytes_to_read, 0)));
    if (count == 0) {
      bytes_read = 0;
      return false;
    }
    memcpy(data_out, body_.data() + offset_, count);
    offset_ += count;
    bytes_read = static_cast<int>(count);
    return true;
  }
  void Cancel() override {}

 private:
  const std::string packed_;
  std::string mime_;
  const CefResponse::HeaderMap headers_;
  int status_ = 200;
  std::string body_;
  size_t offset_ = 0;  // Open and Read run in sequence (CEF), never at once
  IMPLEMENT_REFCOUNTING(PackedFileResource);
};

// Immutable after construction: Create runs off the UI thread.
class PageFactory : public CefSchemeHandlerFactory {
 public:
  PageFactory(std::string domain, std::string root, std::string csp, std::vector<std::string> dynamic_prefixes,
              std::string entry)
      : domain_(std::move(domain)), root_(std::move(root)), csp_(std::move(csp)),
        dynamic_prefixes_(std::move(dynamic_prefixes)), entry_(std::move(entry)) {}

  CefRefPtr<CefResourceHandler> Create(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString&,
                                       CefRefPtr<CefRequest> request) override {
    const bool main_frame = request->GetResourceType() == RT_MAIN_FRAME;
    std::string frame_url;
    std::string parent_url;
    if (frame) {
      frame_url = frame->GetURL().ToString();
      if (CefRefPtr<CefFrame> parent = frame->GetParent()) parent_url = parent->GetURL().ToString();
    }
    // An agent chat's top document is answered after one UI turn: whether it gets a renderer of its
    // own is the app's word (OwnRendererHeaders), and the app may name the browser in the turn that
    // created it.
    // A browser the app already named needs no turn (OwnRendererNeedsUITurn).
    const bool needs_ui_turn =
        OwnRendererNeedsUITurn(main_frame && browser && domain_ == kOwnRendererPageId,
                               browser ? browser->GetIdentifier() : 0, g_own_renderer_browser.load());
    // A request with no frame has nothing to wait for: it is judged now.
    switch (JudgePageRequest(main_frame, frame_url, parent_url, domain_, !frame)) {
      case PageRequestVerdict::kAllow: {
        if (!needs_ui_turn) return Serve(browser, request, main_frame);
        CefRefPtr<PageFactory> self(this);
        return new DeferredPageResource(
            browser, frame, [self, browser, request](const std::string&) { return self->Serve(browser, request, true); },
            /*wait_for_frame=*/false, /*after_ui_turn=*/true);
      }
      case PageRequestVerdict::kRefuse:
        return Forbidden();
      case PageRequestVerdict::kWaitForFrame: {
        CefRefPtr<PageFactory> self(this);
        return new DeferredPageResource(
            browser, frame,
            [self, browser, request, main_frame](const std::string& settled_url) {
              if (!DeferredPageRequestAllowed(settled_url, request->GetFirstPartyForCookies().ToString(), self->domain_))
                return self->Forbidden();
              return self->Serve(browser, request, main_frame);
            },
            /*wait_for_frame=*/true, /*after_ui_turn=*/needs_ui_turn);
      }
    }
    return Forbidden();
  }

 private:
  CefRefPtr<CefResourceHandler> Forbidden() const {
    static char kBody[] = "Forbidden";
    return Respond(403, "Forbidden", "text/plain", Headers(), kBody, sizeof(kBody) - 1);
  }

  // An admitted request: the page's file, a dynamic path, or the live page host.
  CefRefPtr<CefResourceHandler> Serve(CefRefPtr<CefBrowser> browser, CefRefPtr<CefRequest> request,
                                      bool main_frame) const {
    const std::vector<std::pair<std::string, std::string>> own_renderer =
        OwnRendererHeaders(domain_, main_frame, browser ? browser->GetIdentifier() : 0, g_own_renderer_browser.load());
    if (request->GetMethod().ToString() != "GET") {
      static char kBody[] = "Method Not Allowed";
      CefResponse::HeaderMap headers = Headers();
      headers.emplace("Allow", "GET");
      return Respond(405, "Method Not Allowed", "text/plain", headers, kBody, sizeof(kBody) - 1);
    }
    CefURLParts parts;
    std::string file;
    std::string mime;
    const bool parsed = CefParseURL(request->GetURL(), parts);
    if (parsed && IsDynamicPagePath(CefString(&parts.path).ToString(), dynamic_prefixes_)) {
      // A generated file of one page view: only a page in a browser can ask.
      if (browser)
        return new DynamicResource(NextToken(), browser->GetIdentifier(), request->GetURL().ToString(), csp_,
                                   own_renderer);
      static char kBody[] = "Not Found";
      return Respond(404, "Not Found", "text/plain", Headers(), kBody, sizeof(kBody) - 1);
    }
    // Live: the page host answers every file (server, then overlay, then web update, then bundle).
    if (parsed && browser && g_live_pages.load(std::memory_order_relaxed)) {
      return new DynamicResource(NextToken(), browser->GetIdentifier(), request->GetURL().ToString(), csp_, own_renderer);
    }
    std::string path = parsed ? CefString(&parts.path).ToString() : std::string();
    // "/" is the page's entry document (a shared build folder names its own).
    if ((path.empty() || path == "/") && !entry_.empty()) path = "/" + entry_;
    if (parsed && ResolvePagePath(root_, path, &file, &mime)) {
      if (CefRefPtr<CefStreamReader> stream = CefStreamReader::CreateForFile(file)) {
        CefResponse::HeaderMap headers = Headers();
        for (auto& [name, value] : own_renderer) headers.emplace(name, value);
        // A file named by its content (pane.css?h=...): every page of the renderer shares its parse.
        if (IsContentHashedQuery(CefString(&parts.query).ToString())) headers.emplace("Cache-Control", kImmutableCacheControl);
        return new CefStreamResourceHandler(200, "OK", mime, headers, stream);
      }
    }
    // Not in the folder: its packed copy beside it, when the app build stored it so.
    if (parsed && ResolvePackedPagePath(root_, path, &file, &mime)) {
      CefResponse::HeaderMap headers = Headers();
      if (IsContentHashedQuery(CefString(&parts.query).ToString())) headers.emplace("Cache-Control", kImmutableCacheControl);
      return new PackedFileResource(file, mime, headers);
    }
    static char kBody[] = "Not Found";
    return Respond(404, "Not Found", "text/plain", Headers(), kBody, sizeof(kBody) - 1);
  }

  CefResponse::HeaderMap Headers() const {
    CefResponse::HeaderMap headers;
    for (auto& [name, value] : PageResponseHeaders(csp_)) headers.emplace(name, value);
    return headers;
  }

  // body is static storage, so the reader may keep pointing at it.
  static CefRefPtr<CefResourceHandler> Respond(int status, const char* text, const char* mime,
                                               const CefResponse::HeaderMap& headers, char* body, size_t size) {
    return new CefStreamResourceHandler(status, text, mime, headers, CefStreamReader::CreateForData(body, size));
  }

  const std::string domain_;
  const std::string root_;
  const std::string csp_;
  const std::vector<std::string> dynamic_prefixes_;
  const std::string entry_;
  IMPLEMENT_REFCOUNTING(PageFactory);
};

// The artifact frame's host (kArtifactFrameHost): it answers only the exact bootstrap document, to a
// GET for a sub frame that ArtifactNavigationRefused admits (an empty direct child of the agent page
// or the Artifacts page), and refuses everything else. Its own host is its own site, so Chromium puts
// the frame in a renderer apart from the chat's. Stateless, so Create may run on any thread.
class ArtifactFrameFactory : public CefSchemeHandlerFactory {
 public:
  CefRefPtr<CefResourceHandler> Create(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, const CefString&,
                                       CefRefPtr<CefRequest> request) override {
    const bool main_frame = request->GetResourceType() == RT_MAIN_FRAME;
    std::string frame_url;
    std::string parent_url;
    if (frame) {
      frame_url = frame->GetURL().ToString();
      if (CefRefPtr<CefFrame> parent = frame->GetParent()) parent_url = parent->GetURL().ToString();
    }
    const std::string url = request->GetURL().ToString();
    if (url != kArtifactFrameURL || request->GetMethod().ToString() != "GET" ||
        request->GetResourceType() != RT_SUB_FRAME || ArtifactNavigationRefused(main_frame, frame_url, parent_url, url)) {
      static char kBody[] = "Forbidden";
      CefResponse::HeaderMap headers;
      headers.emplace("X-Content-Type-Options", "nosniff");
      return new CefStreamResourceHandler(403, "Forbidden", "text/plain", headers,
                                          CefStreamReader::CreateForData(kBody, sizeof(kBody) - 1));
    }
    CefResponse::HeaderMap headers;
    headers.emplace("Content-Security-Policy", kArtifactCSP);
    headers.emplace("Permissions-Policy", kArtifactPermissionsPolicy);
    headers.emplace("Cache-Control", "no-store");
    headers.emplace("X-Content-Type-Options", "nosniff");
    headers.emplace("Referrer-Policy", "no-referrer");
    // A cross-origin isolated chat (OwnRendererHeaders) loads this frame only with a COEP of its own,
    // and, the frame being on another site now, only when its answer may be embedded cross-origin.
    // Who may embed it is still only frame-ancestors (kArtifactCSP): the agent page and the Artifacts page.
    for (auto& [name, value] : OwnRendererHeaders(kOwnRendererPageId, false, 0, 0)) headers.emplace(name, value);
    headers.emplace("Cross-Origin-Resource-Policy", "cross-origin");
    return new CefStreamResourceHandler(200, "OK", "text/html", headers,
                                        CefStreamReader::CreateForData(kArtifactDocument, sizeof(kArtifactDocument) - 1));
  }

 private:
  IMPLEMENT_REFCOUNTING(ArtifactFrameFactory);
};

// Page id -> its factory (UI thread).
std::map<std::string, CefRefPtr<PageFactory>>& pages() {
  static std::map<std::string, CefRefPtr<PageFactory>> map;
  return map;
}

bool g_global_ready = false;

}  // namespace

void StopDeferredPageRequests() { g_page_requests_stopping.store(true); }

void RegisterPageSchemes(CefRefPtr<CefRequestContext> context) {
  if (!context) return;
  context->RegisterSchemeHandlerFactory(kCmuxPageScheme, kArtifactFrameHost, new ArtifactFrameFactory());
  for (auto& [id, factory] : pages()) {
    context->RegisterSchemeHandlerFactory(kCmuxPageScheme, id, factory);
  }
}

void InstallPageSchemes() {
  g_global_ready = true;
  CefRegisterSchemeHandlerFactory(kCmuxPageScheme, kArtifactFrameHost, new ArtifactFrameFactory());
  for (auto& [id, factory] : pages()) {
    CefRegisterSchemeHandlerFactory(kCmuxPageScheme, id, factory);
  }
}

}  // namespace cmux_shim

using namespace cmux_shim;

namespace {

// Newline-separated prefixes; empty lines are skipped.
std::vector<std::string> SplitPrefixes(const char* text) {
  std::vector<std::string> out;
  if (!text) return out;
  std::string all = text;
  size_t start = 0;
  while (start <= all.size()) {
    size_t end = all.find('\n', start);
    std::string part = all.substr(start, end == std::string::npos ? std::string::npos : end - start);
    if (!part.empty()) out.push_back(part);
    if (end == std::string::npos) break;
    start = end + 1;
  }
  return out;
}

// first_party: only reserved ids; otherwise: never a reserved id.
int AddPage(const char* id, const char* resource_root, const char* csp, bool first_party,
            const char* dynamic_prefixes = nullptr, const char* entry = nullptr) {
  // A plain file name: no path, no escape (ResolvePagePath checks it again).
  std::string entry_name = entry && *entry ? entry : "";
  if (entry_name.find('/') != std::string::npos || entry_name.find('\\') != std::string::npos || entry_name == "." ||
      entry_name == "..") {
    return 0;
  }
  std::string domain;
  if (!id || !NormalizePageId(id, &domain) || !resource_root || !*resource_root) return 0;
  if (IsReservedPageId(domain) != first_party) return 0;
  std::string root;
  if (!page_detail::RealPath(resource_root, &root)) return 0;
  struct stat info;
  if (stat(root.c_str(), &info) != 0 || !S_ISDIR(info.st_mode)) return 0;
  // Pinned to its real path now (a later symlink swap of the given path
  // cannot move it); ResolvePagePath checks real paths again per request.
  CefRefPtr<PageFactory> factory =
      new PageFactory(domain, root, csp ? csp : kCmuxPageDefaultCSP, SplitPrefixes(dynamic_prefixes), entry_name);
  pages()[domain] = factory;
  if (g_global_ready) CefRegisterSchemeHandlerFactory(kCmuxPageScheme, domain, factory);
  ForEachRequestContext([&](CefRefPtr<CefRequestContext> context) {
    context->RegisterSchemeHandlerFactory(kCmuxPageScheme, domain, factory);
  });
  return 1;
}

}  // namespace

extern "C" {

int cmux_shim_page_scheme_add(const char* id, const char* resource_root, const char* csp) {
  return AddPage(id, resource_root, csp, false);
}

int cmux_shim_page_scheme_add_first_party(const char* id, const char* resource_root, const char* csp) {
  return AddPage(id, resource_root, csp, true);
}

int cmux_shim_page_scheme_add_first_party_dynamic(const char* id, const char* resource_root, const char* csp,
                                                  const char* dynamic_prefixes, const char* entry) {
  return AddPage(id, resource_root, csp, true, dynamic_prefixes, entry);
}

int cmux_shim_page_resource_respond(int token, int status, const char* mime, const void* body, size_t length) {
  CefRefPtr<DynamicResource> resource;
  {
    std::lock_guard<std::mutex> lock(pending_mutex());
    auto found = pending().find(token);
    if (found == pending().end()) return 0;
    resource = found->second;
    pending().erase(found);
  }
  std::string bytes;
  if (body && length > 0) bytes.assign(static_cast<const char*>(body), length);
  return resource->Answer(token, status, mime ? mime : "", std::move(bytes)) ? 1 : 0;
}

int cmux_shim_page_resource_respond_ranged(int token, int status, const char* mime, const char* range_headers,
                                           const void* body, size_t length) {
  CefRefPtr<DynamicResource> resource;
  {
    std::lock_guard<std::mutex> lock(pending_mutex());
    auto found = pending().find(token);
    if (found == pending().end()) return 0;
    resource = found->second;
    pending().erase(found);
  }
  std::string bytes;
  if (body && length > 0) bytes.assign(static_cast<const char*>(body), length);
  return resource->Answer(token, status, mime ? mime : "", std::move(bytes), range_headers ? range_headers : "") ? 1 : 0;
}

int cmux_shim_page_resource_respond_page(int token, int status, const char* mime, const char* range_headers,
                                         const char* csp, const void* body, size_t length) {
  CefRefPtr<DynamicResource> resource;
  {
    std::lock_guard<std::mutex> lock(pending_mutex());
    auto found = pending().find(token);
    if (found == pending().end()) return 0;
    resource = found->second;
    pending().erase(found);
  }
  std::string bytes;
  if (body && length > 0) bytes.assign(static_cast<const char*>(body), length);
  return resource->Answer(token, status, mime ? mime : "", std::move(bytes), range_headers ? range_headers : "",
                          csp ? csp : "")
             ? 1
             : 0;
}

void cmux_shim_page_scheme_set_live(int live) { g_live_pages.store(live != 0, std::memory_order_relaxed); }

void cmux_shim_page_own_renderer(int browser_id) { g_own_renderer_browser.store(browser_id > 0 ? browser_id : 0); }

}  // extern "C"
