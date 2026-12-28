import Foundation

/// The one-shot offline document used by HTML/SVG artifact cards. It lives on the agent page's
/// origin so both supported parents can name the same exact endpoint, while the response sandbox
/// gives the rendered document an opaque origin even when the iframe's HTML is rewritten.
public nonisolated struct PageArtifactFrame {
    public nonisolated init() {}
    static let endpoint = "cmux-page://cmux.agent/__artifact"
    static let pageID = "cmux.agent"
    public static let parentIDs: Set<String> = [pageID, "cmux.artifacts"]
    public static let prefix = "__artifact"
    public static func extraDynamicPrefixes(for pageID: String) -> Set<String> {
        parentIDs.contains(pageID.lowercased()) ? ["__shared", "locales", "pane-locales", prefix] : ["__shared", "locales", "pane-locales"]
    }
    static let path = "/__artifact"
    static let csp = "sandbox allow-scripts; default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; font-src data:; connect-src 'none'; frame-src 'none'; worker-src 'none'; form-action 'none'; base-uri 'none'; frame-ancestors cmux-page://cmux.agent cmux-page://cmux.artifacts"
    static let permissionsPolicy = "camera=(), microphone=(), geolocation=(), clipboard-read=(), clipboard-write=()"

    /// The endpoint host/path, allowing a query or fragment so navigation can refuse it as a
    /// self-navigation. `isFrame` below is the exact request served by the scheme handler.
    static func isArtifactURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == PageDescriptor.scheme,
              url.host?.lowercased() == pageID,
              url.port == nil, url.user == nil, url.password == nil,
              url.path == path else { return false }
        return true
    }

    /// The exact endpoint request. Queries and fragments are refused rather than served.
    static func isFrame(_ url: URL?) -> Bool {
        guard isArtifactURL(url), let url else { return false }
        return url.absoluteString == endpoint
    }

    static func isParentPageURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == PageDescriptor.scheme,
              let host = url.host?.lowercased(), parentIDs.contains(host),
              url.port == nil, url.user == nil, url.password == nil else { return false }
        return !isArtifactURL(url)
    }

    /// A frame that is already an artifact, or a passive srcdoc artifact, cannot navigate or load
    /// another document. The parent check prevents an ordinary page's srcdoc from being widened.
    static func contextRestricted(frame: URL?, parent: URL?) -> Bool {
        isArtifactURL(frame) || isArtifactURL(parent) ||
            (frame?.absoluteString == "about:srcdoc" && isParentPageURL(parent))
    }

    /// Only an empty/about:blank direct child of either supported page may load the endpoint once.
    static func navigationRefused(mainFrame: Bool, frame: URL?, parent: URL?, target: URL?) -> Bool {
        if contextRestricted(frame: frame, parent: parent) { return true }
        guard isArtifactURL(target) else { return false }
        guard isFrame(target), !mainFrame, isParentPageURL(parent) else { return true }
        return frame != nil && frame?.absoluteString != "about:blank"
    }

    /// The bootstrap's one-shot postMessage protocol. The parent owns the HTML and CSS strings;
    /// this document never receives a bridge or a network capability. When the parent explicitly
    /// passes `actionsEnabled: true`, installs a frozen `window.cmux` helper and declarative
    /// `data-cmux-run` / `data-cmux-open` click handler using primordials captured before
    /// `document.open()`; all authorization and native confirmation happens in the host.
    static let document = Data(#"""
    <!doctype html>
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
      function buildActionMsg(token, action, command, cwd, url) {
        var msg = createNull(null);
        defineProp(msg, "type", dataDesc("cmux-render-action"));
        defineProp(msg, "token", dataDesc(token));
        defineProp(msg, "action", dataDesc(action));
        if (command !== undefined) defineProp(msg, "command", dataDesc(command));
        if (cwd !== undefined) defineProp(msg, "cwd", dataDesc(cwd));
        if (url !== undefined) defineProp(msg, "url", dataDesc(url));
        return msg;
      }
      function installActions(token) {
        var api = createNull(null);
        defineProp(api, "runCommand", dataDesc(function (command, options) {
          if (typeof command !== "string" || !hasActivation()) return;
          var cwd = options && typeof options.cwd === "string" ? options.cwd : undefined;
          post(buildActionMsg(token, "run-command", command, cwd, undefined), "*");
        }));
        defineProp(api, "openUrl", dataDesc(function (url) {
          if (typeof url !== "string" || !hasActivation()) return;
          post(buildActionMsg(token, "open-url", undefined, undefined, url), "*");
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
          var el = callFn(closestEl, target, "[data-cmux-run], [data-cmux-open]");
          if (!el) return;
          var runCmd = callFn(getAttr, el, "data-cmux-run");
          if (typeof runCmd === "string" && runCmd.length > 0) {
            if (preventDef) callFn(preventDef, ev);
            var cwd = callFn(getAttr, el, "data-cmux-cwd");
            post(buildActionMsg(token, "run-command", runCmd, typeof cwd === "string" && cwd.length > 0 ? cwd : undefined, undefined), "*");
            return;
          }
          var openUrl = callFn(getAttr, el, "data-cmux-open");
          if (typeof openUrl === "string" && openUrl.length > 0) {
            if (preventDef) callFn(preventDef, ev);
            post(buildActionMsg(token, "open-url", undefined, undefined, openUrl), "*");
          }
        }, true);
      }
      var lastHeight = -1;
      var lastWidth = -1;
      var lastViewportWidth = -1;
      var sizeRaf = 0;
      function size() {
        try {
          var docEl = document.documentElement;
          if (!docEl) return;
          var body = document.body;
          var height = docEl.scrollHeight;
          var right = 0;
          if (body) {
            var cs = getComputedStyle(body);
            var mb = parseFloat(cs.marginBottom) || 0;
            var pb = parseFloat(cs.paddingBottom) || 0;
            var sy = window.scrollY || 0;
            var sx = window.scrollX || 0;
            var bottom = 0;
            for (var i = 0; i < body.children.length; i++) {
              var r = body.children[i].getBoundingClientRect();
              if (r.height > 0 && r.bottom + sy > bottom) bottom = r.bottom + sy;
              if (r.width > 0 && r.right + sx > right) right = r.right + sx;
            }
            if (bottom > 0) {
              height = Math.max(bottom + pb + mb, body.scrollHeight > docEl.clientHeight ? Math.max(docEl.scrollHeight, body.scrollHeight) : 0);
            }
          }
          var next = Math.ceil(height);
          var vw = Math.ceil(docEl.clientWidth || 0);
          var sw = Math.ceil(Math.max(docEl.scrollWidth || 0, body ? body.scrollWidth || 0 : 0, right));
          if (next !== lastHeight || (sw > 0 && (sw !== lastWidth || vw !== lastViewportWidth))) {
            lastHeight = next;
            var msg = { type: "cmux-render-size", height: next };
            if (sw > 0) {
              lastWidth = sw;
              lastViewportWidth = vw;
              msg.width = sw;
              if (vw > 0) msg.viewportWidth = vw;
            }
            post(msg, "*");
          }
        } catch (e) {}
      }
      function scheduleSize() {
        if (sizeRaf) return;
        if (typeof requestAnimationFrame === "function") {
          sizeRaf = requestAnimationFrame(function () { sizeRaf = 0; size(); });
        } else {
          size();
        }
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
        if (data.measureHeight !== false) {
          var ro = new ResizeObserver(scheduleSize);
          if (document.documentElement) ro.observe(document.documentElement);
          if (document.body) ro.observe(document.body);
          addEventListener("load",scheduleSize); size();
        }
      }
      addEventListener("message",show);
      post({type:"cmux-render-ready"},"*");
    })();
    </script></head></html>
    """#.utf8)
}
