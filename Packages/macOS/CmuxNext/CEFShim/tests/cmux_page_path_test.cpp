// Checks the cmux-page:// path and MIME rules (CEFShim/src/cmux_page_path.h)
// on a real directory tree with symlinks. No CEF needed:
// scripts/cmux-next/test-cmux-page-path-cpp.sh compiles it alone.
#include <limits.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

#include <fstream>
#include <iostream>
#include <string>
#include <vector>

#include "../src/cmux_page_packed.h"
#include "../src/cmux_page_path.h"

static int g_cases = 0;
static int g_failures = 0;

static void Expect(bool ok, const std::string& what) {
  ++g_cases;
  if (!ok) {
    ++g_failures;
    std::cerr << "FAIL " << what << "\n";
  }
}

static void Write(const std::string& path) {
  std::ofstream(path) << "x";
}

// A request that must be served from `want_suffix` (relative to the root's
// real path) with `want_mime`.
static void Served(const std::string& root, const std::string& real_root, const std::string& url_path,
                   const std::string& want_suffix, const std::string& want_mime) {
  std::string file;
  std::string mime;
  bool ok = cmux_shim::ResolvePagePath(root, url_path, &file, &mime);
  Expect(ok && file == real_root + "/" + want_suffix && mime == want_mime,
         "served " + url_path + " -> " + (ok ? file + " " + mime : "404"));
}

static void Refused(const std::string& root, const std::string& url_path) {
  std::string file;
  std::string mime;
  bool ok = cmux_shim::ResolvePagePath(root, url_path, &file, &mime);
  Expect(!ok && file.empty() && mime.empty(), "404 for " + url_path + (ok ? " (served " + file + ")" : ""));
}

static void Mime(const std::string& path, const char* want) {
  const char* got = cmux_shim::PageMimeType(path);
  bool ok = want ? (got && std::string(got) == want) : got == nullptr;
  Expect(ok, "mime " + path + " -> " + (got ? got : "refused"));
}

static void Id(const std::string& in, const char* want) {
  std::string out;
  bool ok = cmux_shim::NormalizePageId(in, &out);
  Expect(want ? (ok && out == want) : (!ok && out.empty()), "id '" + in + "' -> " + (ok ? out : "refused"));
}

static void Reserved(const std::string& id, bool want) {
  std::string normalized;
  bool valid = cmux_shim::NormalizePageId(id, &normalized);
  Expect(valid && cmux_shim::IsReservedPageId(normalized) == want,
         "reserved '" + id + "' -> " + (valid && cmux_shim::IsReservedPageId(normalized) ? "yes" : "no"));
}

// Review P2: only cmux-page frames of the same host load a page's files;
// a main-frame navigation is the one exception.
static void Allowed(bool main_frame, const std::string& frame_url, const std::string& parent_url,
                    const std::string& domain, bool want) {
  Expect(cmux_shim::PageRequestAllowed(main_frame, frame_url, parent_url, domain) == want,
         "request from '" + frame_url + "' parent '" + parent_url + "' for " + domain);
}

#ifdef __APPLE__
// XZ/LZMA2 of `text` via macOS libcompression (compatible with Python lzma.FORMAT_XZ).
static std::string CompressXZ(const std::string& text) {
  const auto& lib = cmux_shim::packed_detail::LoadLibCompression();
  if (!lib.ready()) return "";
  cmux_shim::packed_detail::CompressionStream stream{};
  if (lib.init(&stream, 0 /* ENCODE */, 0x306 /* LZMA */) != 0) return "";
  stream.src_ptr = reinterpret_cast<const uint8_t*>(text.data());
  stream.src_size = text.size();
  std::string out;
  uint8_t chunk[64 * 1024];
  while (true) {
    stream.dst_ptr = chunk;
    stream.dst_size = sizeof(chunk);
    const int status = lib.process(&stream, 1 /* FINALIZE */);
    out.append(reinterpret_cast<const char*>(chunk), sizeof(chunk) - stream.dst_size);
    if (status == 1 /* END */) break;
    if (status != 0 /* OK */) {
      out.clear();
      break;
    }
  }
  lib.destroy(&stream);
  return out;
}
#endif

// Raw DEFLATE of `text` at level 9 (what pack-webviews-chunks.py writes).
static std::string DeflateRaw(const std::string& text) {
  z_stream stream{};
  if (deflateInit2(&stream, 9, Z_DEFLATED, -15, 9, Z_DEFAULT_STRATEGY) != Z_OK) return "";
  std::string out(deflateBound(&stream, text.size()), '\0');
  stream.next_in = reinterpret_cast<Bytef*>(const_cast<char*>(text.data()));
  stream.avail_in = static_cast<uInt>(text.size());
  stream.next_out = reinterpret_cast<Bytef*>(&out[0]);
  stream.avail_out = static_cast<uInt>(out.size());
  deflate(&stream, Z_FINISH);
  out.resize(stream.total_out);
  deflateEnd(&stream);
  return out;
}

static void WriteBytes(const std::string& path, const std::string& bytes) {
  std::ofstream(path, std::ios::binary) << bytes;
}

// A request the folder answers from its packed copy `want_suffix` with `want_mime`, inflating to `want_body`.
static void ServedPacked(const std::string& root, const std::string& real_root, const std::string& url_path,
                         const std::string& want_suffix, const std::string& want_mime, const std::string& want_body) {
  std::string file;
  std::string mime;
  Expect(!cmux_shim::ResolvePagePath(root, url_path, &file, &mime), "no raw file for " + url_path);
  bool ok = cmux_shim::ResolvePackedPagePath(root, url_path, &file, &mime);
  Expect(ok && file == real_root + "/" + want_suffix && mime == want_mime,
         "packed " + url_path + " -> " + (ok ? file + " " + mime : "404"));
  std::string body;
  Expect(ok && cmux_shim::ReadPackedPage(file, &body) && body == want_body, "packed " + url_path + " inflates");
}

static void RefusedPacked(const std::string& root, const std::string& url_path) {
  std::string file;
  std::string mime;
  bool ok = cmux_shim::ResolvePackedPagePath(root, url_path, &file, &mime);
  Expect(!ok && file.empty() && mime.empty(), "no packed copy for " + url_path + (ok ? " (served " + file + ")" : ""));
}

int main() {
  Allowed(true, "https://evil.test/", "", "cmux.agent", true);
  Allowed(false, "cmux-page://cmux.agent/index.html", "", "cmux.agent", true);
  Allowed(false, "https://evil.test/", "", "cmux.agent", false);
  Allowed(false, "", "", "cmux.agent", false);
  Allowed(false, "cmux-page://cmux.history/", "", "cmux.agent", false);
  Allowed(false, "cmux-page://cmux.agentx/", "", "cmux.agent", false);
  Allowed(false, "cmux-page://cmux.agent.evil/", "", "cmux.agent", false);
  // A child frame being navigated: its parent decides.
  Allowed(false, "about:blank", "cmux-page://cmux.agent/", "cmux.agent", true);
  Allowed(false, "about:blank", "https://evil.test/", "cmux.agent", false);
  // Artifact documents must never inherit the page host's file authority.
  Allowed(false, "cmux-page://cmux.agent/__artifact", "cmux-page://cmux.agent/", "cmux.agent", false);
  Allowed(false, "about:blank", "cmux-page://cmux.agent/__artifact", "cmux.agent", false);
  Allowed(false, "about:srcdoc", "cmux-page://cmux.agent/", "cmux.agent", false);
  {
    using cmux_shim::JudgePageRequest;
    using cmux_shim::PageRequestVerdict;
    auto judged = [](const char* frame, const char* parent, const char* domain, bool settled, PageRequestVerdict want,
                     const std::string& what) { Expect(JudgePageRequest(false, frame, parent, domain, settled) == want, what); };
    // A page's own scripts and styles asked for before the browser side saw its top frame commit
    // (a busy first launch: the frame still reads about:blank, no parent) wait for the frame's URL.
    // Before, every file of the page was refused and the Markdown tab beside Home stayed blank
    // (0 of 10 fresh launches on a new profile showed the page on cmux-lawrence-2).
    judged("about:blank", "", "cmux.markdown", false, PageRequestVerdict::kWaitForFrame, "blank top frame waits");
    judged("", "", "cmux.markdown", false, PageRequestVerdict::kWaitForFrame, "empty top frame waits");
    // Settled, it is judged by what the browser then knows: the page's own document, or refused.
    judged("cmux-page://cmux.markdown/", "", "cmux.markdown", true, PageRequestVerdict::kAllow, "settled page frame");
    judged("about:blank", "", "cmux.markdown", true, PageRequestVerdict::kRefuse, "a top frame that stays blank");
    judged("https://evil.test/", "", "cmux.markdown", true, PageRequestVerdict::kRefuse, "settled web frame");
    judged("cmux-page://cmux.agent/", "", "cmux.markdown", true, PageRequestVerdict::kRefuse, "another cmux page");
    // Nothing else waits: a frame with a URL, a child frame, an artifact context.
    judged("https://evil.test/", "", "cmux.markdown", false, PageRequestVerdict::kRefuse, "web frame never waits");
    judged("about:blank", "https://evil.test/", "cmux.markdown", false, PageRequestVerdict::kRefuse,
           "blank child of a web page never waits");
    judged("about:blank", "cmux-page://cmux.agent/__artifact", "cmux.agent", false, PageRequestVerdict::kRefuse,
           "artifact child never waits");
    judged("cmux-page://cmux.agent/__artifact", "", "cmux.agent", false, PageRequestVerdict::kRefuse,
           "artifact frame never waits");
    // After the wait: the page's document and the page as first party, nothing else.
    using cmux_shim::DeferredPageRequestAllowed;
    Expect(DeferredPageRequestAllowed("cmux-page://cmux.markdown/", "cmux-page://cmux.markdown/", "cmux.markdown"),
           "deferred: page frame, page first party");
    Expect(!DeferredPageRequestAllowed("cmux-page://cmux.markdown/", "https://evil.test/", "cmux.markdown"),
           "deferred: a web document that replaced the page");
    Expect(!DeferredPageRequestAllowed("cmux-page://cmux.markdown/", "", "cmux.markdown"),
           "deferred: no first party");
    Expect(!DeferredPageRequestAllowed("https://evil.test/", "cmux-page://cmux.markdown/", "cmux.markdown"),
           "deferred: frame settled on a web page");
    Expect(!DeferredPageRequestAllowed("about:blank", "cmux-page://cmux.markdown/", "cmux.markdown"),
           "deferred: frame stayed blank");
    Expect(!DeferredPageRequestAllowed("cmux-page://cmux.markdownx/", "cmux-page://cmux.markdownx/", "cmux.markdown"),
           "deferred: a page whose name only starts the same");
    Expect(!DeferredPageRequestAllowed("cmux-page://cmux.agent/__artifact", "cmux-page://cmux.agent/", "cmux.agent"),
           "deferred: artifact frame");
  }
  {
    const std::string page = "cmux-page://cmux.agent/";
    const std::string artifact = cmux_shim::kArtifactFrameURL;
    auto navigation = [&](bool main, const std::string& current, const std::string& parent,
                          const std::string& target, bool refused) {
      Expect(cmux_shim::ArtifactNavigationRefused(main, current, parent, target) == refused,
             "artifact navigation " + current + " -> " + target + " parent " + parent);
    };
    navigation(false, "about:blank", page, artifact, false);
    navigation(false, "", page, artifact, false);
    navigation(true, "about:blank", "", artifact, true);
    const std::string artifacts_page = "cmux-page://cmux.artifacts/";
    navigation(false, "about:blank", artifacts_page, artifact, false);
    navigation(false, "", artifacts_page, artifact, false);
    for (const auto& parent : {"cmux-page://cmux.artifacts.evil/", "cmux-page://cmux.artifactsx/",
                               "cmux-page://evil@cmux.artifacts/", "cmux-page://cmux.artifacts:42/",
                               "https://cmux.artifacts/", "cmux-page://cmux.settings/",
                               "cmux-page://cmux.artifacts@evil/", "cmux-page://cmux.artifacts./"}) {
      navigation(false, "about:blank", parent, artifact, true);
    }
    for (const auto& target : {artifact, artifact + "?copy=1", artifact + "#copy", artifacts_page,
                               std::string("cmux-page://cmux.agent/bridge.js"),
                               std::string("cmux-page://cmux.artifacts/__artifact"),
                               std::string("about:srcdoc"), std::string("about:blank"),
                               std::string("https://example.test/"), std::string("file:///tmp/a.html"),
                               std::string("data:text/html,replace"), std::string("javascript:alert(1)")}) {
      navigation(false, artifact, artifacts_page, target, true);
      navigation(false, "about:srcdoc", artifacts_page, target, true);
      navigation(false, "about:blank", artifact, target, true);
    }
    navigation(false, "about:blank", artifacts_page, artifact + "?copy=1", true);
    navigation(false, "about:blank", artifacts_page, artifact + "#copy", true);
    navigation(false, artifacts_page, artifacts_page, artifact, true);
    Allowed(false, artifact, artifacts_page, "cmux.artifacts", false);
    Allowed(false, "about:blank", artifact, "cmux.artifacts", false);
    Allowed(false, "about:srcdoc", artifacts_page, "cmux.artifacts", false);
    Allowed(false, artifacts_page, "", "cmux.agent", false);

    for (const auto& parent : {"https://evil.test/", "cmux-page://cmux.agent.evil/",
                               "cmux-page://cmux.history/", "cmux-page://evil@cmux.agent/"}) {
      navigation(false, "about:blank", parent, artifact, true);
    }
    for (const auto& target : {artifact, artifact + "?copy=1", page, std::string("about:srcdoc"),
                               std::string("https://example.test/"), std::string("file:///tmp/a.html"),
                               std::string("data:text/html,replace"), std::string("javascript:alert(1)")}) {
      navigation(false, artifact, page, target, true);
      navigation(false, "about:srcdoc", page, target, true);
      navigation(false, "about:blank", artifact, target, true);
    }
    // The Artifacts page's passive previews: the same lockdown. Its one bootstrap (an empty direct
    // child loading the canonical endpoint, as the agent page does) is covered above.
    const std::string artifacts = "cmux-page://cmux.artifacts/";
    for (const auto& target : {std::string("https://example.test/"), std::string("about:srcdoc"),
                               std::string("about:blank"), artifacts, std::string("data:text/html,replace")}) {
      navigation(false, "about:srcdoc", artifacts, target, true);
    }
    navigation(false, "about:blank", artifacts, artifact, false);
    navigation(false, "about:srcdoc", artifacts, artifact, true);
    navigation(false, artifacts, "", "https://example.test/", false);
    Expect(!cmux_shim::ArtifactContextRestricted("about:srcdoc", "cmux-page://cmux.artifacts.evil/"),
           "a look-alike origin is not the Artifacts page");
    Expect(cmux_shim::ArtifactContextRestricted("about:srcdoc", "cmux-page://cmux.artifacts/index.html"),
           "the Artifacts page's srcdoc frames are restricted");
    navigation(false, "about:blank", page, artifact + "?copy=1", true);
    navigation(false, page, "", "https://example.test/", false);
    navigation(false, "about:blank", page, "http://localhost:3000/", false);
    for (const auto& url : {"https://example.test/a.png", "http://127.0.0.1:4000/api", "file:///tmp/a.png",
                            "cmux-page://cmux.agent/index.html", "cmux-agent://pane/index.html"}) {
      Expect(!cmux_shim::ArtifactResourceAllowed(url, true), "offline artifact refuses " + std::string(url));
    }
    Expect(cmux_shim::ArtifactResourceAllowed("data:image/png;base64,AA", true), "inline image allowed");
    Expect(cmux_shim::ArtifactResourceAllowed("blob:null/test", true), "inline media allowed");
    Expect(!cmux_shim::ArtifactResourceAllowed("data:text/html,nested", false), "inline document refused");
    Expect(!cmux_shim::ArtifactResourceAllowed("blob:null/script", false), "blob script refused");
    const std::string policy = cmux_shim::kArtifactCSP;
    Expect(policy.find("sandbox allow-scripts;") == 0 && policy.find("allow-same-origin") == std::string::npos,
           "artifact response enforces opaque origin");
    Expect(policy.find("connect-src 'none'") != std::string::npos &&
               policy.find("frame-src 'none'") != std::string::npos &&
               policy.find("form-action 'none'") != std::string::npos,
           "artifact response refuses connections, children and forms");
    const std::string perm = cmux_shim::kArtifactPermissionsPolicy;
    Expect(perm.find("camera=()") != std::string::npos && perm.find("clipboard-read=()") != std::string::npos,
           "artifact response disables device and clipboard permissions");
    const std::string doc = cmux_shim::kArtifactDocument;
    Expect(doc.find("cmux-render-action") != std::string::npos &&
               doc.find("actionsEnabled === true && typeof data.actionToken === \"string\"") != std::string::npos,
           "artifact bootstrap installs token-gated action helper only when actionsEnabled and actionToken are set");
    // Subframe parity on cmux.agent: allow safe loopback previews, refuse control ports and non-loopback schemes.
    Expect(!cmux_shim::AgentSubframeNavigationRefused(page, "http://127.0.0.1:5173/app"),
           "agent subframe allows local dev server preview");
    Expect(!cmux_shim::AgentSubframeNavigationRefused(page, "http://localhost:3000/"),
           "agent subframe allows localhost preview");
    Expect(!cmux_shim::AgentSubframeNavigationRefused("https://example.com/", "http://127.0.0.1:17320/tag"),
           "ordinary browser tabs are unaffected by agent subframe guard");
    for (const auto& blocked : {
             "http://127.0.0.1:17320/pr-1", "http://localhost:17321/", "http://127.0.0.1:17322/",
             "http://127.0.0.1:31415/", "http://user@127.0.0.1:5173/", "http://127.0.0.1.:5173/",
             "http://[::1]:17320/", "cmux://settings/general", "file:///etc/passwd",
             "https://evil.example/", "cmux-page://cmux.agent/index.html"}) {
      Expect(cmux_shim::AgentSubframeNavigationRefused(page, blocked),
             "agent subframe refuses " + std::string(blocked));
    }
  }
  {
    auto headers = cmux_shim::PageResponseHeaders("default-src 'self'");
    bool xfo = false, corp = false, nosniff = false, csp = false;
    for (auto& [name, value] : headers) {
      xfo |= name == "X-Frame-Options" && value == "SAMEORIGIN";
      corp |= name == "Cross-Origin-Resource-Policy" && value == "same-origin";
      nosniff |= name == "X-Content-Type-Options" && value == "nosniff";
      csp |= name == "Content-Security-Policy" && value == "default-src 'self'; frame-ancestors 'self'";
    }
    Expect(xfo && corp && nosniff && csp, "page response headers");
    auto kept = cmux_shim::PageResponseHeaders("default-src 'none'; frame-ancestors 'none'");
    bool same = false;
    for (auto& [name, value] : kept) same |= name == "Content-Security-Policy" && value == "default-src 'none'; frame-ancestors 'none'";
    Expect(same, "a CSP with its own frame-ancestors is kept");
  }
  {
    // The focused agent chat's top document is cross-origin isolated (COOP same-origin + COEP
    // credentialless), which Chromium's one-renderer-per-site map keys apart: the site's isolated
    // renderer. Never Origin-Agent-Cluster: Chromium CHECKs in the browser process on that opt-in from
    // a non-HTTP(S) origin such as cmux-page (the app died on the first chat opened so).
    auto has = [](const std::vector<std::pair<std::string, std::string>>& headers, const char* name,
                  const char* value) {
      for (auto& [n, v] : headers)
        if (n == name && v == value) return true;
      return false;
    };
    auto never_oac = [](const std::vector<std::pair<std::string, std::string>>& headers) {
      for (auto& [n, v] : headers)
        if (n == "Origin-Agent-Cluster") return false;
      return true;
    };
    auto own = cmux_shim::OwnRendererHeaders("cmux.agent", true, 7, 7);
    Expect(own.size() == 2 && has(own, "Cross-Origin-Opener-Policy", "same-origin") &&
               has(own, "Cross-Origin-Embedder-Policy", "credentialless"),
           "the named chat's document is cross-origin isolated");
    Expect(never_oac(own), "no Origin-Agent-Cluster on a cmux-page document (Chromium CHECK)");
    Expect(cmux_shim::OwnRendererHeaders("cmux.agent", true, 8, 7).empty(), "another chat keeps sharing");
    Expect(cmux_shim::OwnRendererHeaders("cmux.agent", true, 0, 0).empty(), "no chat named, no headers");
    // Its workers and frames load inside an isolated document only with a COEP of their own.
    for (int owner : {0, 7}) {
      auto sub = cmux_shim::OwnRendererHeaders("cmux.agent", false, 7, owner);
      Expect(sub.size() == 1 && has(sub, "Cross-Origin-Embedder-Policy", "credentialless") && never_oac(sub),
             "a chat's worker, frame or subresource carries COEP");
    }
    Expect(cmux_shim::OwnRendererHeaders("cmux.markdown", true, 7, 7).empty(), "another page id keeps sharing");
    Expect(cmux_shim::OwnRendererHeaders("cmux.markdown", false, 7, 7).empty(), "another page id gets no COEP");
    // A chat's top document waits one UI turn only while the app may still name its browser.
    Expect(!cmux_shim::OwnRendererNeedsUITurn(true, 7, 7), "the named chat's document is answered now");
    Expect(cmux_shim::OwnRendererNeedsUITurn(true, 8, 7), "another chat waits the turn (it may be named in it)");
    Expect(cmux_shim::OwnRendererNeedsUITurn(true, 7, 0), "no chat named yet: wait the turn");
    Expect(cmux_shim::OwnRendererNeedsUITurn(true, 0, 0), "no browser id: wait the turn");
    Expect(!cmux_shim::OwnRendererNeedsUITurn(false, 8, 7), "not a chat's top document: no turn");
  }
  char tmpl[] = "/tmp/cmux-page-path.XXXXXX";
  if (!mkdtemp(tmpl)) return 2;
  // The root is given through a symlink on purpose (macOS's /tmp is one too),
  // so the check must compare real paths on both sides.
  const std::string made = tmpl;
  const std::string base = made + ".link";
  if (symlink(made.c_str(), base.c_str()) != 0) return 2;
  const std::string root = base + "/root";
  char real_base[PATH_MAX];
  if (!realpath(base.c_str(), real_base)) return 2;
  const std::string real_root = std::string(real_base) + "/root";

  mkdir(root.c_str(), 0700);
  mkdir((root + "/sub").c_str(), 0700);
  mkdir((root + "/sub/deeper").c_str(), 0700);
  mkdir((base + "/outside").c_str(), 0700);
  mkdir((base + "/root2").c_str(), 0700);
  Write(root + "/index.html");
  Write(root + "/app.js");
  Write(root + "/data.txt");
  Write(root + "/sub/page.css");
  Write(root + "/sub/deeper/index.html");
  Write(root + "/a b.json");
  Write(base + "/outside/secret.html");
  Write(base + "/root2/secret.html");
  symlink("../outside/secret.html", (root + "/link-out.html").c_str());  // escapes the root
  symlink("../root2", (root + "/link2").c_str());                        // /root2 prefix trick
  symlink("app.js", (root + "/inner.mjs").c_str());                      // stays inside
  symlink(base.c_str(), (root + "/up").c_str());                         // absolute escape

  Served(root, real_root, "/", "index.html", "text/html");
  Served(root, real_root, "/index.html", "index.html", "text/html");
  Served(root, real_root, "/app.js", "app.js", "text/javascript");
  Served(root, real_root, "/sub/page.css", "sub/page.css", "text/css");
  Served(root, real_root, "/sub/deeper/", "sub/deeper/index.html", "text/html");
  Served(root, real_root, "//sub//page.css", "sub/page.css", "text/css");
  Served(root, real_root, "/a%20b.json", "a b.json", "application/json");
  // A symlink inside the root to a file inside the root: served as the
  // file it resolves to (the real file's extension decides the type).
  Served(root, real_root, "/inner.mjs", "app.js", "text/javascript");

  Refused(root, "");
  Refused(root, "app.js");                   // not absolute
  Refused(root, "/missing.html");
  Refused(root, "/sub");                     // a directory, not a file
  Refused(root, "/sub/");                    // no index.html there
  Refused(root, "/data.txt");                // MIME refusal
  Refused(root, "/../outside/secret.html");
  Refused(root, "/sub/../app.js");           // any .. component, even one that stays inside
  Refused(root, "/./app.js");
  Refused(root, "/%2e%2e/outside/secret.html");
  Refused(root, "/%2E%2E/outside/secret.html");
  Refused(root, "/.%2e/outside/secret.html");
  Refused(root, "/%2e%2e%2foutside%2fsecret.html");  // encoded slashes too
  Refused(root, "/sub%2f..%2f..%2foutside/secret.html");
  Refused(root, "/link-out.html");           // symlink escape
  Refused(root, "/link2/secret.html");       // /root2 is not below /root
  Refused(root, "/up/outside/secret.html");  // absolute symlink escape
  Refused(root, "/app.js%00.html");          // NUL
  Refused(root, "/%zz.html");                // bad escape
  Refused(root, "/app.js%");                 // truncated escape
  Refused(root, "/sub\\..\\app.js");         // backslash
  Refused(base + "/nope", "/index.html");    // missing root
  Refused(root + "/index.html", "/");        // root is a file
  // The root itself is reached through a symlink that leaves nothing out.
  symlink(root.c_str(), (base + "/root-link").c_str());
  Served(base + "/root-link", real_root, "/app.js", "app.js", "text/javascript");

  // Packed copies (cmux_page_packed.h): a chunk the app build stored as `<name>.deflate`.
  {
    std::string chunk = "export const view = 1;\n";
    for (int i = 0; i < 2000; ++i) chunk += "export function f" + std::to_string(i) + "() { return " + std::to_string(i) + "; }\n";
    mkdir((root + "/chunks").c_str(), 0700);
    WriteBytes(root + "/pane.css.deflate", DeflateRaw(".chat{color:blue}"));
    WriteBytes(root + "/chunks/view.mjs.deflate", DeflateRaw(chunk));
    WriteBytes(root + "/chunks/raw.mjs", "raw");
    WriteBytes(root + "/chunks/raw.mjs.deflate", DeflateRaw("stale"));
    WriteBytes(root + "/chunks/notes.txt.deflate", DeflateRaw("text"));
    WriteBytes(root + "/chunks/broken.mjs.deflate", "\xff\xff\xff\xff");
    WriteBytes(root + "/chunks/cut.mjs.deflate", DeflateRaw(chunk).substr(0, 100));
    WriteBytes(root + "/chunks/tail.mjs.deflate", DeflateRaw("x") + "more");
    WriteBytes(base + "/outside/secret.mjs.deflate", DeflateRaw("secret"));
    symlink("../../outside/secret.mjs.deflate", (root + "/chunks/escape.mjs.deflate").c_str());  // leaves the root
    symlink("view.mjs.deflate", (root + "/chunks/other.mjs.deflate").c_str());  // another file's copy
    ServedPacked(root, real_root, "/chunks/view.mjs", "chunks/view.mjs.deflate", "text/javascript", chunk);
    ServedPacked(root, real_root, "/pane.css", "pane.css.deflate", "text/css", ".chat{color:blue}");
    ServedPacked(base + "/root-link", real_root, "/chunks/view.mjs", "chunks/view.mjs.deflate", "text/javascript", chunk);
    // The file itself wins over a packed copy beside it (an incremental build copied it again).
    std::string file;
    std::string mime;
    Expect(cmux_shim::ResolvePagePath(root, "/chunks/raw.mjs", &file, &mime) && file == real_root + "/chunks/raw.mjs",
           "a raw chunk is served as itself");
    // A packed copy is never served under its own name: .deflate has no MIME type.
    Refused(root, "/chunks/view.mjs.deflate");
    RefusedPacked(root, "/chunks/missing.mjs");
    RefusedPacked(root, "/chunks/notes.txt");                   // the file's own type is outside the table
    RefusedPacked(root, "/chunks/escape.mjs");                  // symlink escape
    RefusedPacked(root, "/chunks/other.mjs");                   // a link to another file's copy
    RefusedPacked(root, "/chunks/../chunks/view.mjs");          // the path rules hold
    RefusedPacked(root, "/%2e%2e/outside/secret.mjs");
    RefusedPacked(root, "/chunks/view.mjs.deflate");            // no double suffix lookup of a missing file
    for (const char* bad : {"/chunks/broken.mjs", "/chunks/cut.mjs", "/chunks/tail.mjs"}) {
      std::string body = "x";
      Expect(cmux_shim::ResolvePackedPagePath(root, bad, &file, &mime) && !cmux_shim::ReadPackedPage(file, &body) &&
                 body.empty(),
             std::string("a broken packed copy is a 404: ") + bad);
    }
    // A copy that inflates past the limit is refused.
    std::string big(1 << 20, 'a');
    std::string inflated;
    Expect(!cmux_shim::InflateRawPage(DeflateRaw(big), &inflated, big.size() - 1) && inflated.empty(),
           "inflating past the limit fails");
    Expect(cmux_shim::InflateRawPage(DeflateRaw(big), &inflated, big.size()) && inflated == big,
           "inflating up to the limit works");
    Expect(cmux_shim::InflateRawPage(DeflateRaw(""), &inflated) && inflated.empty(), "an empty file inflates");

    // XZ/LZMA2 packed sibling copies (`.xz`): path resolution & symlink/direct-request guards hold
    // on every platform; libcompression decompression runs on macOS.
    WriteBytes(root + "/chunks/xz-bad.mjs.xz", "\xfd\x37\x7a\x58\x5a\x00\xff\xff");
    WriteBytes(base + "/outside/secret.css.xz", "\xfd\x37\x7a\x58\x5a\x00");
    symlink("../../outside/secret.css.xz", (root + "/chunks/xz-escape.css.xz").c_str());
    Refused(root, "/chunks/xz-bad.mjs.xz");
    RefusedPacked(root, "/chunks/xz-bad.mjs.xz");
    RefusedPacked(root, "/chunks/xz-escape.css");
    Expect(!cmux_shim::DecompressXZPage("", &inflated) && inflated.empty(), "empty xz stream fails");
    {
      std::string body = "x";
      Expect(cmux_shim::ResolvePackedPagePath(root, "/chunks/xz-bad.mjs", &file, &mime) &&
                 file == real_root + "/chunks/xz-bad.mjs.xz" && mime == "text/javascript" &&
                 !cmux_shim::ReadPackedPage(file, &body) && body.empty(),
             "a broken xz packed copy is a 404");
    }
#ifdef __APPLE__
    const std::string xz_css = ".pane{display:grid;gap:8px}\n";
    WriteBytes(root + "/xz-style.css.xz", CompressXZ(xz_css));
    WriteBytes(root + "/chunks/xz-view.mjs.xz", CompressXZ(chunk));
    WriteBytes(root + "/chunks/xz-tail.mjs.xz", CompressXZ("ok") + "extra");
    ServedPacked(root, real_root, "/xz-style.css", "xz-style.css.xz", "text/css", xz_css);
    ServedPacked(root, real_root, "/chunks/xz-view.mjs", "chunks/xz-view.mjs.xz", "text/javascript", chunk);
    Refused(root, "/xz-style.css.xz");
    RefusedPacked(root, "/xz-style.css.xz");
    {
      std::string body = "x";
      Expect(cmux_shim::ResolvePackedPagePath(root, "/chunks/xz-tail.mjs", &file, &mime) &&
                 !cmux_shim::ReadPackedPage(file, &body) && body.empty(),
             "an xz packed copy with trailing bytes is a 404");
    }
    std::string xz_big = CompressXZ(big);
    Expect(!cmux_shim::DecompressXZPage(xz_big, &inflated, big.size() - 1) && inflated.empty(),
           "xz decompressing past the limit fails");
    Expect(cmux_shim::DecompressXZPage(xz_big, &inflated, big.size()) && inflated == big,
           "xz decompressing up to the limit works");
#endif
  }

  // Consolidated chunks.pack (CMUXPK01) archive lookup: serves .mjs/.css/.woff2, respects raw &
  // .deflate precedence, refuses direct chunks.pack requests, symlink escapes, and corrupt payloads.
  {
    auto make_archive = [](std::vector<std::pair<std::string, std::string>> entries) {
      std::sort(entries.begin(), entries.end(),
                [](const auto& a, const auto& b) { return a.first < b.first; });
      const uint32_t count = static_cast<uint32_t>(entries.size());
      const uint32_t table_end = 12u + count * 16u;
      uint32_t names_total = 0;
      for (const auto& [k, _] : entries) names_total += static_cast<uint32_t>(k.size());
      std::string out("CMUXPK01", 8);
      auto push_le32 = [&](uint32_t v) {
        out.push_back(static_cast<char>(v & 0xff));
        out.push_back(static_cast<char>((v >> 8) & 0xff));
        out.push_back(static_cast<char>((v >> 16) & 0xff));
        out.push_back(static_cast<char>((v >> 24) & 0xff));
      };
      push_le32(count);
      uint32_t name_cur = table_end;
      uint32_t data_cur = table_end + names_total;
      for (const auto& [k, v] : entries) {
        push_le32(name_cur);
        push_le32(static_cast<uint32_t>(k.size()));
        push_le32(data_cur);
        push_le32(static_cast<uint32_t>(v.size()));
        name_cur += static_cast<uint32_t>(k.size());
        data_cur += static_cast<uint32_t>(v.size());
      }
      for (const auto& [k, _] : entries) out.append(k);
      for (const auto& [_, v] : entries) out.append(v);
      return out;
    };

    const std::string adir = base + "/archive-root";
    mkdir((adir).c_str(), 0700);
    mkdir((adir + "/chunks").c_str(), 0700);
    mkdir((adir + "/assets").c_str(), 0700);
    mkdir((adir + "/other").c_str(), 0700);
    const std::string chunk_body = "export const archived = 'hello';\n";
    const std::string font_body("wOF2\x00\x01\x00\x00", 8);
#ifdef __APPLE__
    const std::string xz_chunk_body = "export const archivedXz = 'hello-xz';\n";
    const std::string xz_chunk_payload = CompressXZ(xz_chunk_body);
#else
    const std::string xz_chunk_payload = "\xfd\x37\x7a\x58\x5a\x00";
#endif
    WriteBytes(adir + "/chunks/chunks.pack", make_archive({
        {"view.mjs", DeflateRaw(chunk_body)},
        {"view-xz.mjs.xz", xz_chunk_payload},
        {"corrupt-xz.mjs.xz", "\xfd\x37\x7a\x58\x5a\x00\xff\xff"},
        {"raw.mjs", DeflateRaw("stale-raw")},
        {"override.mjs", DeflateRaw("stale-deflate")},
        {"corrupt.mjs", "\xff\xff\xff\xff"},
    }));
    WriteBytes(adir + "/chunks/raw.mjs", "fresh-raw");
    WriteBytes(adir + "/chunks/override.mjs.deflate", DeflateRaw("fresh-deflate"));
    WriteBytes(adir + "/assets/chunks.pack", make_archive({{"font.woff2", DeflateRaw(font_body)}}));
    // Symlinked chunks.pack pointing to another dir inside root must be refused.
    WriteBytes(adir + "/other/secret.pack", make_archive({{"secret.mjs", DeflateRaw("nope")}}));
    mkdir((adir + "/escape").c_str(), 0700);
    symlink("../other/secret.pack", (adir + "/escape/chunks.pack").c_str());

    std::string arch, entry, mime, body;
    Expect(cmux_shim::ResolvePackedArchivePagePath(adir, "/chunks/view.mjs", &arch, &entry, &mime) &&
               entry == "view.mjs" && mime == "text/javascript" &&
               cmux_shim::ReadPackedArchivePage(arch, entry, &body) && body == chunk_body,
           "serves .mjs from chunks.pack");
#ifdef __APPLE__
    Expect(cmux_shim::ResolvePackedArchivePagePath(adir, "/chunks/view-xz.mjs", &arch, &entry, &mime) &&
               entry == "view-xz.mjs" && mime == "text/javascript" &&
               cmux_shim::ReadPackedArchivePage(arch, entry, &body) && body == xz_chunk_body,
           "serves .mjs.xz entry from chunks.pack");
#endif
    Expect(!cmux_shim::ResolvePackedArchivePagePath(adir, "/chunks/view-xz.mjs.xz", &arch, &entry, &mime),
           "direct .xz archive request is refused");
    Expect(cmux_shim::ResolvePackedArchivePagePath(adir, "/chunks/corrupt-xz.mjs", &arch, &entry, &mime) &&
               !cmux_shim::ReadPackedArchivePage(arch, entry, &body) && body.empty(),
           "corrupt .xz chunks.pack entry returns false");
    Expect(cmux_shim::ResolvePackedArchivePagePath(adir, "/assets/font.woff2", &arch, &entry, &mime) &&
               entry == "font.woff2" && mime == "font/woff2" &&
               cmux_shim::ReadPackedArchivePage(arch, entry, &body) && body == font_body,
           "serves .woff2 from assets/chunks.pack");
    // Direct requests for chunks.pack, missing entries, symlinked archives, and corrupt payloads fail.
    Refused(adir, "/chunks/chunks.pack");
    Expect(!cmux_shim::ResolvePackedArchivePagePath(adir, "/chunks/chunks.pack", &arch, &entry, &mime),
           "chunks.pack itself is refused");
    Expect(!cmux_shim::ResolvePackedArchivePagePath(adir, "/escape/secret.mjs", &arch, &entry, &mime),
           "symlinked chunks.pack is refused");
    Expect(cmux_shim::ResolvePackedArchivePagePath(adir, "/chunks/corrupt.mjs", &arch, &entry, &mime) &&
               !cmux_shim::ReadPackedArchivePage(arch, entry, &body) && body.empty(),
           "corrupt chunks.pack entry returns false");
    Expect(cmux_shim::ResolvePackedArchivePagePath(adir, "/chunks/missing.mjs", &arch, &entry, &mime) &&
               !cmux_shim::ReadPackedArchivePage(arch, entry, &body) && body.empty(),
           "missing chunks.pack entry returns false");
  }

  Mime("/a.html", "text/html");
  Mime("/a.js", "text/javascript");
  Mime("/a.mjs", "text/javascript");
  Mime("/a.css", "text/css");
  Mime("/a.json", "application/json");
  Mime("/a.svg", "image/svg+xml");
  Mime("/a.wasm", "application/wasm");
  Mime("/a.woff", "font/woff");
  Mime("/a.woff2", "font/woff2");
  Mime("/a.ttf", "font/ttf");
  Mime("/a.otf", "font/otf");
  Mime("/a.htm", nullptr);
  Mime("/a.png", nullptr);
  Mime("/a.txt", nullptr);
  Mime("/a.HTML", nullptr);
  Mime("/a", nullptr);
  Mime("/.html", "text/html");
  Mime("/dir.js/file", nullptr);

  Id("cmux.settings", "cmux.settings");
  Id("cmux.history", "cmux.history");
  Id("CMUX.Apps", "cmux.apps");
  Id("cmux.agent", "cmux.agent");
  Id("a-b.c0", "a-b.c0");
  Id("", nullptr);
  Id(".cmux", nullptr);
  Id("cmux.", nullptr);
  Id("cmux..apps", nullptr);
  Id("-cmux", nullptr);
  Id("cmux/apps", nullptr);
  Id("cmux_apps", nullptr);
  Id("cmux apps", nullptr);
  Id("cmux:apps", nullptr);
  Id(std::string(254, 'a'), nullptr);

  // Reserved hosts (PageID.isReserved in CmuxNextPages): "cmux" and every
  // "cmux." id. cmux_shim_page_scheme_add refuses them; only the first-party
  // export serves them.
  Reserved("cmux.agent", true);
  Reserved("cmux.settings", true);
  Reserved("cmux.agentx", true);
  Reserved("CMUX.Apps", true);
  Reserved("cmux", true);
  Reserved("cmuxapps", false);
  Reserved("com.example.app", false);
  Reserved("mycmux.agent", false);
  Reserved("cmux-agent", false);

  // Dynamic prefixes (PageDescriptor.dynamicPrefixes): the first non-empty
  // component, percent-decoded, names one; the folder never serves it.
  const std::vector<std::string> prefixes = {"__patch", "asset"};
  Expect(cmux_shim::IsDynamicPagePath("/__patch/t/a.patch", prefixes), "dynamic /__patch/t/a.patch");
  Expect(cmux_shim::IsDynamicPagePath("/asset", prefixes), "dynamic /asset");
  Expect(cmux_shim::IsDynamicPagePath("//asset/x.png", prefixes), "dynamic //asset/x.png");
  Expect(cmux_shim::IsDynamicPagePath("/%61sset/x.png", prefixes), "dynamic /%61sset/x.png");
  Expect(!cmux_shim::IsDynamicPagePath("/", prefixes), "not dynamic /");
  Expect(!cmux_shim::IsDynamicPagePath("/index.html", prefixes), "not dynamic /index.html");
  Expect(!cmux_shim::IsDynamicPagePath("/assets/x.png", prefixes), "not dynamic /assets/x.png");
  Expect(!cmux_shim::IsDynamicPagePath("/x/asset/y", prefixes), "not dynamic /x/asset/y");
  Expect(!cmux_shim::IsDynamicPagePath("/asset%zz/x", prefixes), "not dynamic bad escape");
  Expect(!cmux_shim::IsDynamicPagePath("/asset/x", {}), "not dynamic without prefixes");

  // Local network prompts: granted only for a cmux page and only for the
  // local network kinds.
  Expect(cmux_shim::GrantsCmuxPageLocalNetwork("cmux-page://cmux.home-channels", 1u << 27), "grant loopback to Home");
  Expect(cmux_shim::GrantsCmuxPageLocalNetwork("cmux-page://cmux.agent", (1u << 25) | (1u << 26)), "grant local network to agent");
  Expect(!cmux_shim::GrantsCmuxPageLocalNetwork("https://example.com", 1u << 27), "no grant to a web page");
  Expect(!cmux_shim::GrantsCmuxPageLocalNetwork("cmux-page://com.example.app", 1u << 27), "no grant to an app page");
  Expect(!cmux_shim::GrantsCmuxPageLocalNetwork("cmux-page://cmux.settings", (1u << 27) | (1u << 8)), "no grant with geolocation");
  Expect(!cmux_shim::GrantsCmuxPageLocalNetwork("cmux-page://cmux.settings", 0), "no grant for nothing");

  // A ranged dynamic answer (a video's byte range) keeps only Content-Range and
  // Accept-Ranges, never a page header, and never a value that splits a header.
  {
    auto kept = cmux_shim::PageRangeHeaders(
        "Content-Range: bytes 0-9/100\naccept-ranges: bytes\nContent-Security-Policy: default-src *\n"
        "X-Frame-Options: ALLOW\nContent-Range: bytes 1-2/3\rInjected: yes");
    Expect(kept.size() == 2, "range headers keep two, got " + std::to_string(kept.size()));
    Expect(kept.size() > 0 && kept[0].first == "Content-Range" && kept[0].second == "bytes 0-9/100", "range headers Content-Range");
    Expect(kept.size() > 1 && kept[1].first == "Accept-Ranges" && kept[1].second == "bytes", "range headers Accept-Ranges");
    Expect(cmux_shim::PageRangeHeaders("").empty(), "range headers empty");
    Expect(std::string(cmux_shim::PageStatusText(206)) == "Partial Content", "status text 206");
    Expect(std::string(cmux_shim::PageStatusText(416)) == "Range Not Satisfiable", "status text 416");
    Expect(std::string(cmux_shim::PageStatusText(200)) == "OK", "status text 200");
  }

  // The live web loop's CSP for one answer (cmux_shim_page_resource_respond_page): kept as given,
  // dropped when it would split a header.
  {
    const std::string dev = "default-src 'none'; connect-src ws://127.0.0.1:4200 http://127.0.0.1:4200";
    Expect(cmux_shim::PageHeaderValue(dev) == dev, "live csp kept");
    Expect(cmux_shim::PageHeaderValue("default-src *\r\nX-Frame-Options: ALLOW").empty(), "live csp with CRLF dropped");
    Expect(cmux_shim::PageHeaderValue("default-src *\nInjected: yes").empty(), "live csp with LF dropped");
    Expect(cmux_shim::PageHeaderValue("").empty(), "live csp empty");
  }

  // A page host's Content-Type goes to CEF as a bare type and a charset: a dev server's
  // `text/html; charset=utf-8` as the type drew the page's source as plain text.
  {
    std::string mime, charset;
    cmux_shim::SplitPageMimeType("text/html; charset=utf-8", &mime, &charset);
    Expect(mime == "text/html" && charset == "utf-8", "content type split: " + mime + " / " + charset);
    cmux_shim::SplitPageMimeType("Text/JavaScript;Charset=\"UTF-8\"", &mime, &charset);
    Expect(mime == "text/javascript" && charset == "utf-8", "content type case and quotes: " + mime + " / " + charset);
    cmux_shim::SplitPageMimeType("image/png", &mime, &charset);
    Expect(mime == "image/png" && charset.empty(), "content type without parameters");
    cmux_shim::SplitPageMimeType("text/plain; format=flowed; charset=iso-8859-1", &mime, &charset);
    Expect(mime == "text/plain" && charset == "iso-8859-1", "content type other parameters dropped");
    cmux_shim::SplitPageMimeType("", &mime, &charset);
    Expect(mime.empty() && charset.empty(), "content type empty");
  }

  // A video's first chunk of a longer file is one answer to the rest of the file: Chromium takes a
  // cmux-page:// answer's length as the file's (Leo, 2026-11-03: "i can neither preview a vid in
  // place nor have it pop up anymore"). The page host's 8 MiB of a 12 MB recording at bytes=0-.
  {
    const int64_t mib8 = 8 << 20, total = 12'345'678;
    const std::vector<std::pair<std::string, std::string>> first = {
        {"Content-Range", "bytes 0-" + std::to_string(mib8 - 1) + "/" + std::to_string(total)},
        {"Accept-Ranges", "bytes"}};
    cmux_shim::PageRangedStream stream;
    Expect(cmux_shim::PlanRangedStream("bytes=0-", 206, first, mib8, &stream), "a first chunk of a longer file streams");
    Expect(stream.length == total, "the answer's length is the rest of the file, got " + std::to_string(stream.length));
    Expect(stream.next == mib8 && stream.total == total, "the next chunk starts after the first");
    Expect(stream.headers.size() == 2 && stream.headers[0].second == "bytes 0-12345677/12345678",
           "the answer's Content-Range names the rest of the file");
    Expect(cmux_shim::PageRangedStreamNextRange(stream) == "bytes=8388608-", "the next ask is open-ended from there");
    // The second chunk is the rest; it must start where the first ended and stay the same file.
    const auto second = cmux_shim::PageRangeHeaders("Content-Range: bytes 8388608-12345677/12345678\n");
    Expect(cmux_shim::AcceptRangedChunk(&stream, 206, second, total - mib8), "the next chunk is taken");
    Expect(stream.next == total, "the stream ends at the file's end");
    Expect(!cmux_shim::AcceptRangedChunk(&stream, 206, second, total - mib8), "nothing past the end is taken");

    // A seek: Chromium asks again from the middle; the page host's chunk from there streams too.
    const auto middle = cmux_shim::PageRangeHeaders("Content-Range: bytes 9000000-17388607/30000000\n");
    Expect(cmux_shim::PlanRangedStream("bytes=9000000-", 206, middle, mib8, &stream) && stream.next == 9'000'000 + mib8,
           "a seek's first chunk streams");
    Expect(stream.length == 21'000'000, "a seek's answer is the rest from there");

    // CEF skips a Range request's answer to the range's first byte before it reads (PlanPageSkip). A
    // 206 that starts there is already there: the whole skip is reported, or every request past the
    // first byte failed and a recording with its index at its end never played. Any other answer
    // fails the skip, as it did before the handler had one.
    const int64_t tail = 225'804'288;
    const auto at_tail = cmux_shim::PageRangeHeaders("Content-Range: bytes 225804288-225981441/225981442");
    Expect(cmux_shim::PlanPageSkip(206, at_tail, tail) == tail, "a 206 at its range's first byte is skipped whole");
    Expect(cmux_shim::PlanPageSkip(206, at_tail, tail - 1) == 0, "a 206 starting elsewhere fails the skip");
    Expect(cmux_shim::PlanPageSkip(206, {}, tail) == 0, "a 206 with no Content-Range fails the skip");
    Expect(cmux_shim::PlanPageSkip(200, {}, 3) == 0, "a whole 200 answer is never skipped through");
    Expect(cmux_shim::PlanPageSkip(404, {}, 3) == 0, "a 404 never reports a successful skip");
    Expect(cmux_shim::PlanPageSkip(416, cmux_shim::PageRangeHeaders("Content-Range: bytes */100"), 99) == 0,
           "a 416 fails the skip, as before");
    Expect(cmux_shim::PlanPageSkip(206, at_tail, 0) == 0, "no skip asked, none made");

    // Chunks that are not the next part of the same file are refused (the stream fails).
    cmux_shim::PlanRangedStream("bytes=0-", 206, first, mib8, &stream);
    Expect(!cmux_shim::AcceptRangedChunk(&stream, 206, cmux_shim::PageRangeHeaders("Content-Range: bytes 0-9/12345678"), 10),
           "a chunk from another place is refused");
    Expect(!cmux_shim::AcceptRangedChunk(&stream, 206, cmux_shim::PageRangeHeaders("Content-Range: bytes 8388608-8388617/99"), 10),
           "a chunk of a file of another size is refused");
    Expect(!cmux_shim::AcceptRangedChunk(&stream, 404, {}, 0), "a refused chunk (the grant is gone) fails the stream");
    Expect(!cmux_shim::AcceptRangedChunk(&stream, 206, cmux_shim::PageRangeHeaders("Content-Range: bytes 8388608-8388617/12345678"), 9),
           "a chunk shorter than its Content-Range is refused");

    // Answers that are already whole stay as they are: a closed range, a 200, a 416, a bad header.
    Expect(!cmux_shim::PlanRangedStream("bytes=0-1", 206, cmux_shim::PageRangeHeaders("Content-Range: bytes 0-1/8"), 2, &stream),
           "a closed range is answered as asked");
    Expect(!cmux_shim::PlanRangedStream("bytes=0-", 206, cmux_shim::PageRangeHeaders("Content-Range: bytes 0-7/8"), 8, &stream),
           "a chunk that reaches the end is the whole answer");
    Expect(!cmux_shim::PlanRangedStream("bytes=0-", 200, {}, 8, &stream), "a 200 is the whole file");
    Expect(!cmux_shim::PlanRangedStream("bytes=99-", 416, cmux_shim::PageRangeHeaders("Content-Range: bytes */8"), 0, &stream),
           "a 416 stays a 416");
    Expect(!cmux_shim::PlanRangedStream("bytes=4-", 206, cmux_shim::PageRangeHeaders("Content-Range: bytes 0-1/8"), 2, &stream),
           "a chunk from another place than asked is not streamed");
    Expect(!cmux_shim::PlanRangedStream("bytes=0-", 206, cmux_shim::PageRangeHeaders("Content-Range: bytes 0-3/8"), 2, &stream),
           "a chunk shorter than its Content-Range is not streamed");
    Expect(!cmux_shim::PlanRangedStream("bytes=-4", 206, cmux_shim::PageRangeHeaders("Content-Range: bytes 4-5/8"), 2, &stream),
           "a suffix range is not streamed");
    Expect(cmux_shim::PlanRangedStream("", 206, cmux_shim::PageRangeHeaders("Content-Range: bytes 0-1/8"), 2, &stream) &&
               stream.length == 8,
           "a request with no Range header streams the whole file");
  }

  // Only a bundled file named by its content may be kept by the renderer (pane.css?h=...).
  {
    Expect(cmux_shim::IsContentHashedQuery("h=0123abcd"), "an 8-digit content hash is kept");
    Expect(cmux_shim::IsContentHashedQuery("h=" + std::string(64, 'f')), "a 64-digit content hash is kept");
    Expect(!cmux_shim::IsContentHashedQuery(""), "a file with no query is not kept");
    Expect(!cmux_shim::IsContentHashedQuery("h=0123abc"), "a hash under 8 digits is not kept");
    Expect(!cmux_shim::IsContentHashedQuery("h=" + std::string(65, 'f')), "a hash over 64 digits is not kept");
    Expect(!cmux_shim::IsContentHashedQuery("h=0123ABCD"), "upper-case digits are not kept");
    Expect(!cmux_shim::IsContentHashedQuery("h=0123abcd&x=1"), "another parameter after the hash is not kept");
    Expect(!cmux_shim::IsContentHashedQuery("v=0123abcd"), "another parameter is not kept");
  }

  // cmux-page:// asks for V8's code cache (pane.js compiles once, not on every launch), which
  // Chromium allows only for a standard scheme; the rest of its options stay as they were.
  {
    namespace opt = cmux_shim::page_scheme_option;
    const int options = cmux_shim::kCmuxPageSchemeOptions;
    Expect((options & opt::kCodeCache) != 0, "cmux-page registers as a code cache scheme");
    Expect(opt::kCodeCache == (1 << 7), "the code cache bit is the fork's CMUX_CEF_SCHEME_OPTION_CODE_CACHE (1 << 7)");
    Expect((options & opt::kStandard) != 0, "cmux-page stays standard (Chromium's code cache needs it)");
    Expect(options == (opt::kStandard | opt::kSecure | opt::kCorsEnabled | opt::kFetchEnabled | opt::kCodeCache),
           "cmux-page is standard, secure, CORS, fetch and code cache, nothing else (no local, CSP bypass or isolation)");
  }

  // Artifact bootstrap frame pacing parity with PageArtifactFrame.swift.
  {
    const std::string doc(cmux_shim::kArtifactDocument);
    Expect(doc.find("data.measureHeight !== false") != std::string::npos,
           "C++ artifact bootstrap skips ResizeObserver when measureHeight is false");
    Expect(doc.find("requestAnimationFrame") != std::string::npos,
           "C++ artifact bootstrap coalesces ResizeObserver sizing onto requestAnimationFrame");
    Expect(doc.find("lastHeight") != std::string::npos,
           "C++ artifact bootstrap deduplicates unchanged cmux-render-size heights");
  }

  // CMUXPK02 solid-block XZ + standalone archive lookup.
  {
    auto append_le32 = [](std::string* dst, uint32_t v) {
      dst->push_back(static_cast<char>(v & 0xff));
      dst->push_back(static_cast<char>((v >> 8) & 0xff));
      dst->push_back(static_cast<char>((v >> 16) & 0xff));
      dst->push_back(static_cast<char>((v >> 24) & 0xff));
    };
    struct V2Rec {
      std::string name;
      uint32_t block_idx;
      uint32_t data_off;
      uint32_t data_len;
      std::string standalone;
    };
    auto make_v2 = [&](std::vector<V2Rec> recs, const std::vector<std::string>& blocks) {
      std::sort(recs.begin(), recs.end(), [](const V2Rec& a, const V2Rec& b) { return a.name < b.name; });
      std::string out("CMUXPK02", 8);
      append_le32(&out, static_cast<uint32_t>(recs.size()));
      append_le32(&out, static_cast<uint32_t>(blocks.size()));
      const uint32_t entries_end = 16u + static_cast<uint32_t>(recs.size()) * 20u;
      const uint32_t tables_end = entries_end + static_cast<uint32_t>(blocks.size()) * 8u;
      uint32_t name_off = tables_end;
      uint32_t data_off = tables_end;
      for (const auto& r : recs) data_off += static_cast<uint32_t>(r.name.size());
      for (const auto& r : recs) {
        append_le32(&out, name_off);
        append_le32(&out, static_cast<uint32_t>(r.name.size()));
        append_le32(&out, r.block_idx);
        if (!r.standalone.empty()) {
          append_le32(&out, data_off);
          append_le32(&out, static_cast<uint32_t>(r.standalone.size()));
          data_off += static_cast<uint32_t>(r.standalone.size());
        } else {
          append_le32(&out, r.data_off);
          append_le32(&out, r.data_len);
        }
        name_off += static_cast<uint32_t>(r.name.size());
      }
      for (const auto& blk : blocks) {
        append_le32(&out, data_off);
        append_le32(&out, static_cast<uint32_t>(blk.size()));
        data_off += static_cast<uint32_t>(blk.size());
      }
      for (const auto& r : recs) out.append(r.name);
      for (const auto& r : recs) {
        if (!r.standalone.empty()) out.append(r.standalone);
      }
      for (const auto& blk : blocks) out.append(blk);
      return out;
    };

    const std::string v2dir = base + "/archive-v2-root";
    mkdir(v2dir.c_str(), 0700);
    mkdir((v2dir + "/chunks").c_str(), 0700);
    const std::string part_a = "export const solidA = 'alpha';\n";
    const std::string part_b = "export const solidB = 'beta';\n";
    const std::string hot_js = "export const hotDeflate = 1;\n";
    const std::string solo_xz_raw = "export const soloXz = 2;\n";
#ifdef __APPLE__
    const std::string solid_blk = CompressXZ(part_a + part_b);
    const std::string solo_xz = CompressXZ(solo_xz_raw);
#else
    const std::string solid_blk = "\xfd\x37\x7a\x58\x5a\x00";
    const std::string solo_xz = "\xfd\x37\x7a\x58\x5a\x00";
#endif
    WriteBytes(
        v2dir + "/chunks/chunks.pack",
        make_v2(
            {
                {"a.mjs", 0u, 0u, static_cast<uint32_t>(part_a.size()), ""},
                {"b.mjs", 0u, static_cast<uint32_t>(part_a.size()), static_cast<uint32_t>(part_b.size()), ""},
                {"hot.mjs", cmux_shim::kPackedArchiveV2StandaloneDeflate, 0u, 0u, DeflateRaw(hot_js)},
                {"solo.mjs", cmux_shim::kPackedArchiveV2StandaloneXz, 0u, 0u, solo_xz},
                {"oob.mjs", 0u, 9999u, 10u, ""},
                {"badblk.mjs", 1u, 0u, 4u, ""},
            },
            {solid_blk, "\xfd\x37\x7a\x58\x5a\x00\xff\xff"}));
    std::string arch, entry, mime, body;
    Expect(cmux_shim::ResolvePackedArchivePagePath(v2dir, "/chunks/hot.mjs", &arch, &entry, &mime) &&
               cmux_shim::ReadPackedArchivePage(arch, entry, &body) && body == hot_js,
           "CMUXPK02 serves standalone raw-DEFLATE entry");
#ifdef __APPLE__
    Expect(cmux_shim::ResolvePackedArchivePagePath(v2dir, "/chunks/a.mjs", &arch, &entry, &mime) &&
               cmux_shim::ReadPackedArchivePage(arch, entry, &body) && body == part_a,
           "CMUXPK02 serves first entry from solid XZ block");
    Expect(cmux_shim::ResolvePackedArchivePagePath(v2dir, "/chunks/b.mjs", &arch, &entry, &mime) &&
               cmux_shim::ReadPackedArchivePage(arch, entry, &body) && body == part_b,
           "CMUXPK02 serves second entry from solid XZ block");
    Expect(cmux_shim::ResolvePackedArchivePagePath(v2dir, "/chunks/solo.mjs", &arch, &entry, &mime) &&
               cmux_shim::ReadPackedArchivePage(arch, entry, &body) && body == solo_xz_raw,
           "CMUXPK02 serves standalone XZ entry");
    Expect(!cmux_shim::ReadPackedArchivePage(arch, "oob.mjs", &body) && body.empty(),
           "CMUXPK02 rejects out-of-bounds solid slice");
#endif
    Expect(!cmux_shim::ReadPackedArchivePage(arch, "badblk.mjs", &body) && body.empty(),
           "CMUXPK02 rejects corrupt solid XZ block");
    Expect(!cmux_shim::ReadPackedArchivePage(arch, "missing.mjs", &body) && body.empty(),
           "CMUXPK02 returns false for missing entry");
  }

  std::string cleanup = "rm -rf '" + made + "' '" + base + "'";
  if (system(cleanup.c_str()) != 0) std::cerr << "warning: could not remove " << base << "\n";
  std::cout << g_cases << " cases, " << g_failures << " failures\n";
  return g_failures == 0 && g_cases > 0 ? 0 : 1;
}
