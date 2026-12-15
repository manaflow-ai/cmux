// Offline artifact documents for the shared CEF agent and artifacts pages. No CEF dependency;
// exercised by test-cmux-page-path-cpp.sh alongside the scheme's path policy.
#ifndef CMUX_SHIM_ARTIFACT_PAGE_H_
#define CMUX_SHIM_ARTIFACT_PAGE_H_

#include <string>

namespace cmux_shim {
// The frame lives on a host of its own, a different site from the pages that embed it
// (cmux.agent, cmux.artifacts), so the agent's code runs in a renderer apart from the chat's
// (shim_page_scheme.mm's ArtifactFrameFactory answers it; no page is served there).
inline constexpr char kArtifactFrameHost[] = "cmux.render";
inline constexpr char kArtifactFrameURL[] = "cmux-page://cmux.render/__artifact";
inline constexpr char kArtifactCSP[] =
    "sandbox allow-scripts; default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
    "img-src data: blob:; media-src data: blob:; font-src data:; connect-src 'none'; "
    "frame-src 'none'; worker-src 'none'; form-action 'none'; base-uri 'none'; "
    "frame-ancestors cmux-page://cmux.agent cmux-page://cmux.artifacts";
inline constexpr char kArtifactPermissionsPolicy[] =
    "camera=(), microphone=(), geolocation=(), clipboard-read=(), clipboard-write=()";

inline bool IsArtifactFrameURL(const std::string& url) {
  return url.substr(0, url.find_first_of("?#")) == kArtifactFrameURL;
}

inline bool IsPageOriginURL(const std::string& url, const std::string& origin) {
  return url.compare(0, origin.size(), origin) == 0 &&
         (url.size() == origin.size() || url[origin.size()] == '/' || url[origin.size()] == '?' ||
          url[origin.size()] == '#');
}

inline bool IsAgentPageURL(const std::string& url) { return IsPageOriginURL(url, "cmux-page://cmux.agent"); }

// Pages whose srcdoc frames hold saved documents (PageDescriptor.passiveFrames): the agent page
// and the Artifacts page. Such a frame can neither navigate nor load anything but inline media.
inline bool IsPassiveFramePageURL(const std::string& url) {
  return IsAgentPageURL(url) || IsPageOriginURL(url, "cmux-page://cmux.artifacts");
}

// The canonical artifact route is shared by exactly these parent origins. A prefix
// match alone would also trust lookalike hosts, credentials or ports.
inline bool IsArtifactParentPageURL(const std::string& url) {
  return !IsArtifactFrameURL(url) && IsPassiveFramePageURL(url);
}

inline bool ArtifactContextRestricted(const std::string& frame, const std::string& parent) {
  return IsArtifactFrameURL(frame) || IsArtifactFrameURL(parent) ||
         (frame == "about:srcdoc" && IsPassiveFramePageURL(parent));
}

// Only an empty, direct child of an allowed page may load the bootstrap once.
// After commit, self navigation (including refresh), children and srcdoc
// replacement are denied, regardless of the destination's scheme.
inline bool ArtifactNavigationRefused(bool main, const std::string& frame, const std::string& parent,
                                      const std::string& target) {
  if (ArtifactContextRestricted(frame, parent)) return true;
  if (IsArtifactFrameURL(target)) {
    return main || target != kArtifactFrameURL || !IsArtifactParentPageURL(parent) ||
           (!frame.empty() && frame != "about:blank");
  }
  return false;
}

inline bool ArtifactResourceAllowed(const std::string& url, bool image_media_or_font) {
  return image_media_or_font && (url.rfind("data:", 0) == 0 || url.rfind("blob:", 0) == 0);
}

// Parity with WebKit `AgentPaneNavigation.decision` + `URL.isAgentPanePreview`: inside an agent
// pane (`cmux-page://cmux.agent`), any non-artifact subframe navigation may only target an initial
// artifact/blank/srcdoc URL or a loopback preview (`http(s)://localhost[:port]` or
// `http(s)://127.0.0.1[:port]` with no userinfo and not on local control ports 17320, 17321,
// 17322, 31415). Everything else (app schemes, file://, remote origins, control ports) is refused.
inline bool AgentSubframeNavigationRefused(const std::string& main_url, const std::string& target_url) {
  if (!IsAgentPageURL(main_url)) return false;
  if (target_url == kArtifactFrameURL || target_url == "about:blank" || target_url == "about:srcdoc") {
    return false;
  }
  std::string lower;
  lower.reserve(target_url.size());
  for (unsigned char c : target_url) {
    lower.push_back(static_cast<char>(c >= 'A' && c <= 'Z' ? c + ('a' - 'A') : c));
  }
  size_t host_start = 0;
  if (lower.rfind("http://", 0) == 0) {
    host_start = 7;
  } else if (lower.rfind("https://", 0) == 0) {
    host_start = 8;
  } else {
    return true;
  }
  size_t auth_end = lower.find_first_of("/?#", host_start);
  std::string authority = auth_end == std::string::npos
                              ? lower.substr(host_start)
                              : lower.substr(host_start, auth_end - host_start);
  if (authority.empty() || authority.find('@') != std::string::npos || authority.find('\\') != std::string::npos) {
    return true;
  }
  std::string host = authority;
  std::string port_str;
  size_t colon = authority.find(':');
  if (colon != std::string::npos) {
    host = authority.substr(0, colon);
    port_str = authority.substr(colon + 1);
  }
  if (host != "localhost" && host != "127.0.0.1") return true;
  if (!port_str.empty()) {
    int port = 0;
    for (char c : port_str) {
      if (c < '0' || c > '9') return true;
      port = port * 10 + (c - '0');
      if (port > 65535) return true;
    }
    if (port == 17320 || port == 17321 || port == 17322 || port == 31415) return true;
  }
  return false;
}

// Same one-shot protocol as AgentPaneRenderFrame / PageArtifactFrame. The response's sandbox
// makes the origin opaque even if an embedder omits its iframe sandbox. When the parent explicitly
// passes `actionsEnabled: true`, installs a frozen `window.cmux` helper and declarative
// `data-cmux-run` / `data-cmux-open` click handler using primordials captured before
// `document.open()`; all authorization and native confirmation happens in the host.
inline char kArtifactDocument[] = R"HTML(<!doctype html>
<html><head><meta charset="utf-8"><meta name="referrer" content="no-referrer"><script>
"use strict";
(function () {
  var host = parent;
  var post = host.postMessage.bind(host);
  var createNull = Object.create;
  var defineProp = Object.defineProperty;
  var getOwnDesc = Object.getOwnPropertyDescriptor;
  var hasOwn = Object.prototype.hasOwnProperty;
  var freezeObj = Object.freeze;
  var callFn = Function.prototype.call.bind(Function.prototype.call);
  var isTrustedEv = typeof Event !== "undefined" ? new Event("x") : null;
  var isTrustedDesc = isTrustedEv ? getOwnDesc(isTrustedEv, "isTrusted") : null;
  var getIsTrusted = isTrustedDesc && isTrustedDesc.get;
  var targetDesc = typeof Event !== "undefined" ? getOwnDesc(Event.prototype, "target") : null;
  var getTarget = targetDesc && targetDesc.get;
  var nodeTypeDesc = typeof Node !== "undefined" ? getOwnDesc(Node.prototype, "nodeType") : null;
  var getNodeType = nodeTypeDesc && nodeTypeDesc.get;
  var preventDef = typeof Event !== "undefined" ? Event.prototype.preventDefault : null;
  var uaDesc = typeof Navigator !== "undefined" ? getOwnDesc(Navigator.prototype, "userActivation") : null;
  var getUA = uaDesc && uaDesc.get;
  var activeDesc = typeof UserActivation !== "undefined" ? getOwnDesc(UserActivation.prototype, "isActive") : null;
  var getIsActive = activeDesc && activeDesc.get;
  var closestEl = Element.prototype.closest;
  var getAttr = Element.prototype.getAttribute;
  var addListener = EventTarget.prototype.addEventListener;
  function dataDesc(v) {
    var d = createNull(null);
    d.value = v;
    d.enumerable = true;
    return d;
  }
  function hasActivation() {
    if (!getUA || !getIsActive) return false;
    try {
      var ua = callFn(getUA, navigator);
      return !!(ua && callFn(getIsActive, ua));
    } catch (e) { return false; }
  }
  function isEventTrusted(ev) {
    try {
      var own = getOwnDesc(ev, "isTrusted");
      if (own && callFn(hasOwn, own, "get") && own.get) return callFn(own.get, ev) === true;
      if (getIsTrusted) return callFn(getIsTrusted, ev) === true;
    } catch (e) {}
    return false;
  }
  function buildActionMsg(token, action, command, cwd, url, text) {
    var msg = createNull(null);
    defineProp(msg, "type", dataDesc("cmux-render-action"));
    defineProp(msg, "token", dataDesc(token));
    defineProp(msg, "action", dataDesc(action));
    if (command !== undefined) defineProp(msg, "command", dataDesc(command));
    if (cwd !== undefined) defineProp(msg, "cwd", dataDesc(cwd));
    if (url !== undefined) defineProp(msg, "url", dataDesc(url));
    if (text !== undefined) defineProp(msg, "text", dataDesc(text));
    return msg;
  }
  function installActions(token) {
    var api = createNull(null);
    defineProp(api, "runCommand", dataDesc(function (command, options) {
      if (typeof command !== "string" || !hasActivation()) return;
      var cwd = options && typeof options.cwd === "string" ? options.cwd : undefined;
      post(buildActionMsg(token, "run-command", command, cwd, undefined, undefined), "*");
    }));
    defineProp(api, "openUrl", dataDesc(function (url) {
      if (typeof url !== "string" || !hasActivation()) return;
      post(buildActionMsg(token, "open-url", undefined, undefined, url, undefined), "*");
    }));
    defineProp(api, "draftReply", dataDesc(function (text) {
      if (typeof text !== "string" || !hasActivation()) return;
      post(buildActionMsg(token, "draft-reply", undefined, undefined, undefined, text), "*");
    }));
    freezeObj(api);
    var winDesc = dataDesc(api);
    winDesc.writable = false;
    winDesc.configurable = false;
    defineProp(window, "cmux", winDesc);
    callFn(addListener, window, "click", function (ev) {
      if (!isEventTrusted(ev) || !hasActivation()) return;
      var target = getTarget ? callFn(getTarget, ev) : null;
      if (!target || !getNodeType || callFn(getNodeType, target) !== 1) return;
      var el = callFn(closestEl, target, "[data-cmux-run], [data-cmux-open], [data-cmux-draft]");
      if (!el) return;
      var runCmd = callFn(getAttr, el, "data-cmux-run");
      if (typeof runCmd === "string" && runCmd.length > 0) {
        if (preventDef) callFn(preventDef, ev);
        var cwd = callFn(getAttr, el, "data-cmux-cwd");
        post(buildActionMsg(token, "run-command", runCmd, typeof cwd === "string" && cwd.length > 0 ? cwd : undefined, undefined, undefined), "*");
        return;
      }
      var openUrl = callFn(getAttr, el, "data-cmux-open");
      if (typeof openUrl === "string" && openUrl.length > 0) {
        if (preventDef) callFn(preventDef, ev);
        post(buildActionMsg(token, "open-url", undefined, undefined, openUrl, undefined), "*");
        return;
      }
      var draftText = callFn(getAttr, el, "data-cmux-draft");
      if (typeof draftText === "string" && draftText.length > 0) {
        if (preventDef) callFn(preventDef, ev);
        post(buildActionMsg(token, "draft-reply", undefined, undefined, undefined, draftText), "*");
      }
    }, true);
  }
  function size() {
    try {
      var docEl = document.documentElement;
      if (!docEl) return;
      var body = document.body;
      var height = docEl.scrollHeight;
      if (body) {
        var cs = getComputedStyle(body);
        var mb = parseFloat(cs.marginBottom) || 0;
        var pb = parseFloat(cs.paddingBottom) || 0;
        var sy = window.scrollY || 0;
        var bottom = 0;
        for (var i = 0; i < body.children.length; i++) {
          var r = body.children[i].getBoundingClientRect();
          if (r.height > 0 && r.bottom + sy > bottom) bottom = r.bottom + sy;
        }
        if (bottom > 0) {
          height = Math.max(bottom + pb + mb, body.scrollHeight > docEl.clientHeight ? Math.max(docEl.scrollHeight, body.scrollHeight) : 0);
        }
      }
      post({type:"cmux-render-size",height:Math.ceil(height)},"*");
    } catch (e) {}
  }
  function show(event) {
    var data = event.data;
    if (event.source !== host || !data || data.type !== "cmux-render" || typeof data.html !== "string") return;
    removeEventListener("message",show);
    document.open();
    if (data.actionsEnabled === true && typeof data.actionToken === "string" && data.actionToken.length > 0) {
      installActions(data.actionToken);
    }
    document.write(data.html);
    document.close();
    var theme = document.createElement("style");
    theme.textContent = typeof data.css === "string" ? data.css : "";
    var head = document.head || document.documentElement;
    head.insertBefore(theme,head.firstChild);
    addEventListener("message", function(update) {
      if (update.source !== host || update.data?.type !== "cmux-render-theme") return;
      if (typeof update.data.css === "string") theme.textContent = update.data.css;
    });
    var ro = new ResizeObserver(size);
    ro.observe(document.documentElement);
    if (document.body) ro.observe(document.body);
    addEventListener("load",size); size();
  }
  addEventListener("message",show);
  post({type:"cmux-render-ready"},"*");
})();
</script></head></html>)HTML";
}  // namespace cmux_shim
#endif  // CMUX_SHIM_ARTIFACT_PAGE_H_
