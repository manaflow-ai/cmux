public import CmuxNextCompat
public import Foundation

/// Protected (DRM) media a Chromium page could not play, and whether its tab reopens in WebKit.
///
/// cmux's Chromium loads the Widevine CDM but has no VMP signature, so a licence server that
/// enforces VMP refuses its key: Spotify plays a track's clear lead (10 to 20 s), stalls waiting for
/// the key, and skips; Netflix, Disney+, Tidal and the like fail the same way. Where the CDM is
/// missing, `navigator.requestMediaKeySystemAccess("com.widevine.alpha", ...)` is refused outright.
/// WebKit plays them with FairPlay. ``probeScript`` watches the page's EME calls and reports the
/// first failure (``reason``); the host moves the tab to WebKit (`BrowserDRMFallback`).
public nonisolated struct BrowserProtectedMedia: Sendable, Hashable {
    /// The key system the page asked for (`com.widevine.alpha`).
    public let keySystem: String
    /// How it failed: ``refused`` (no key system access), or a licence failure: `update-rejected`
    /// (the CDM refused the licence), `key-status-internal-error` or `key-status-output-restricted`
    /// (no usable key), `license-http-403` (the licence request's HTTP status), `license-network`
    /// or `waiting-for-key` (a player waited for a key that never came).
    public let reason: String

    /// A refusal of the key system itself.
    public static let refused = "refused"

    /// - Parameters:
    ///   - keySystem: The key system the page asked for.
    ///   - reason: How it failed (``refused`` by default).
    public init(keySystem: String, reason: String = BrowserProtectedMedia.refused) {
        self.keySystem = keySystem
        self.reason = reason
    }

    /// Whether the key system was granted and its licence failed (the VMP case), not refused.
    public var isLicenceFailure: Bool { reason != Self.refused }

    /// Whether this is a protected key system cmux's Chromium cannot serve: Widevine, PlayReady or
    /// FairPlay. Clear Key (`org.w3.clearkey`) is not: Chromium has it, and a refusal there is the
    /// page's own configuration.
    public var needsAnotherEngine: Bool {
        let name = keySystem.lowercased()
        return ["com.widevine.alpha", "com.microsoft.playready", "com.apple.fps"].contains { name == $0 || name.hasPrefix($0 + ".") }
    }

    /// Whether the tab reopens in WebKit at the same address.
    ///
    /// - Parameters:
    ///   - engineIsChromium: The tab is a Chromium tab (a WebKit tab never reopens).
    ///   - enginePinned: Someone asked for this tab's engine (`--engine chromium`, a site rule for
    ///     Chromium): their choice wins.
    ///   - alreadyReopened: The tab reopened once already.
    /// - Returns: True to reopen it in WebKit.
    public func reopensInWebKit(engineIsChromium: Bool, enginePinned: Bool, alreadyReopened: Bool) -> Bool {
        engineIsChromium && needsAnotherEngine && !enginePinned && !alreadyReopened
    }

    /// The binding the relay script calls in the media world (`BrowserMediaState.world`).
    static let channel = "cmuxProtectedMedia"
    /// The `<html>` attribute the page-world probe writes the failure to, `keySystem` or
    /// `keySystem|reason` (DOM attributes cross worlds; a `CustomEvent`'s detail may not).
    static let attribute = "data-cmux-protected-media-refused"
    /// The event the probe sends after writing ``attribute``.
    static let event = "cmux-protected-media-refused"
    /// How long a player may wait for a key (`waitingforkey`) before it counts as a failure, when
    /// no key of the document became usable and no licence request is still in flight.
    static let waitingForKeyMilliseconds = 4000
    /// How long a licence failure (an `update` rejected, bad key statuses, a licence request's 4xx/5xx
    /// or network error) waits for any key of the document to become usable before it is reported:
    /// a second session's key, a refreshed token's retry or a retried 503 clears it.
    static let licenceGraceMilliseconds = 3000

    /// The page-world probe. It wraps `Navigator.prototype.requestMediaKeySystemAccess` and reports,
    /// once per document, the first of:
    ///
    /// - a protected key system refused, with no protected request of the document granted within
    ///   1.5 s (sites probe several configurations first): `refused`;
    /// - after a grant, a licence that fails and no key of the document becomes usable within
    ///   ``licenceGraceMilliseconds``: the session's `update` rejected; key statuses that are all
    ///   `internal-error` or `output-restricted`; the HTTP request that carries a session's licence
    ///   challenge (its bytes, or their base64, as the body of a `fetch` or `XMLHttpRequest`)
    ///   answered 4xx/5xx or failing;
    /// - a `waitingforkey` that no key or playback clears within ``waitingForKeyMilliseconds``, with
    ///   no licence request in flight then (a slow licence server is waited for, up to three more
    ///   bounds: a request that never answers is reported too).
    ///
    /// Once any key of the document is usable, nothing is reported (a site that plays has nothing to
    /// fix, whatever a later request answers).
    ///
    /// Each of these is an event the page's own EME calls produce, not a poll. The page gets the
    /// original results either way; wrapped functions keep the original `toString`.
    public static let probeScript = """
    (() => {
      const proto = globalThis.Navigator && Navigator.prototype;
      const original = proto && proto.requestMediaKeySystemAccess;
      if (typeof original !== "function" || original.__cmuxProbe) return;
      const isProtected = (name) => /^(com\\.widevine\\.alpha|com\\.microsoft\\.playready|com\\.apple\\.fps)(\\.|$)/i.test(name);
      let granted = false;
      let reported = false;
      let usable = false;
      let protectedName = null;
      let waiting = 0;
      let suspect = 0;
      let inflight = 0;
      const pending = [];
      const report = (name, reason) => {
        if (reported) return;
        reported = true;
        const root = document.documentElement;
        if (!root) return;
        root.setAttribute("\(attribute)", reason ? name + "|" + reason : name);
        document.dispatchEvent(new Event("\(event)"));
      };
      const fail = (name, reason) => {
        if (usable || suspect) return;
        suspect = setTimeout(() => { suspect = 0; if (!usable) report(name, reason); }, \(licenceGraceMilliseconds));
      };
      const masked = (made, original) => {
        Object.defineProperty(made, "__cmuxProbe", { value: true });
        Object.defineProperty(made, "toString", { value: () => original.toString() });
        return made;
      };
      const wrap = (target, key, make) => {
        const original = target && target[key];
        if (typeof original !== "function" || original.__cmuxProbe) return;
        try {
          Object.defineProperty(target, key, { value: masked(make(original), original), writable: true, configurable: true });
        } catch (_) {}
      };
      const settle = (info) => { const at = pending.indexOf(info); if (at >= 0) pending.splice(at, 1); };
      const keyUsable = () => {
        usable = true;
        pending.length = 0;
        if (waiting) { clearTimeout(waiting); waiting = 0; }
        if (suspect) { clearTimeout(suspect); suspect = 0; }
      };
      const bytesOf = (body) => {
        if (body instanceof ArrayBuffer) return new Uint8Array(body);
        if (ArrayBuffer.isView(body)) return new Uint8Array(body.buffer, body.byteOffset, body.byteLength);
        return null;
      };
      const base64 = (bytes) => { let text = ""; for (const byte of bytes) text += String.fromCharCode(byte); return btoa(text); };
      const licenceOf = (body) => {
        if (!pending.length || body == null) return null;
        const bytes = bytesOf(body);
        for (const info of pending) {
          const challenge = info.challenge;
          if (bytes) {
            if (bytes.length === challenge.length && bytes.every((byte, at) => byte === challenge[at])) return info;
          } else if (typeof body === "string" && challenge.length >= 16) {
            info.base64 = info.base64 || base64(challenge);
            const urlSafe = info.base64.replace(/\\+/g, "-").replace(/\\//g, "_").replace(/=+$/, "");
            if (body.includes(info.base64) || body.includes(urlSafe)) return info;
          }
        }
        return null;
      };
      const watchSession = (session, name) => {
        if (!session || typeof session.addEventListener !== "function") return;
        const info = { name, challenge: null, base64: null };
        session.addEventListener("message", (event) => {
          const message = event && event.message;
          if (!message) return;
          info.challenge = new Uint8Array(message.slice ? message.slice(0) : message);
          info.base64 = null;
          if (!pending.includes(info)) pending.push(info);
        });
        session.addEventListener("keystatuseschange", () => {
          const statuses = [];
          try { session.keyStatuses.forEach((status) => statuses.push(String(status))); } catch (_) {}
          if (statuses.includes("usable")) return keyUsable();
          const bad = statuses.find((status) => status === "internal-error" || status === "output-restricted");
          if (bad && statuses.every((status) => status === "internal-error" || status === "output-restricted")) fail(name, "key-status-" + bad);
        });
        wrap(session, "update", (update) => function () {
          const result = update.apply(this, arguments);
          Promise.resolve(result).then(() => settle(info), () => { settle(info); fail(name, "update-rejected"); });
          return result;
        });
      };
      const watchKeys = (keys, name) => {
        protectedName = name;
        wrap(keys, "createSession", (create) => function () {
          const session = create.apply(this, arguments);
          watchSession(session, name);
          return session;
        });
      };
      const watchAccess = (access, name) => wrap(access, "createMediaKeys", (create) => function () {
        const result = create.apply(this, arguments);
        Promise.resolve(result).then((keys) => keys && watchKeys(keys, name), () => {});
        return result;
      });
      const answered = (info, status) => {
        inflight = Math.max(0, inflight - 1);
        if (status >= 400) fail(info.name, "license-http-" + status);
      };
      const lost = (info) => { inflight = Math.max(0, inflight - 1); fail(info.name, "license-network"); };
      wrap(globalThis, "fetch", (fetch) => function (input, init) {
        const info = licenceOf(init && init.body);
        const result = fetch.apply(this, arguments);
        if (info) {
          inflight += 1;
          Promise.resolve(result).then((response) => answered(info, response.status), () => lost(info));
        }
        return result;
      });
      if (globalThis.XMLHttpRequest) wrap(XMLHttpRequest.prototype, "send", (send) => function (body) {
        const info = licenceOf(body);
        if (info) {
          inflight += 1;
          this.addEventListener("load", () => answered(info, this.status), { once: true });
          this.addEventListener("error", () => lost(info), { once: true });
          this.addEventListener("abort", () => { inflight = Math.max(0, inflight - 1); }, { once: true });
          this.addEventListener("timeout", () => lost(info), { once: true });
          try { return send.apply(this, arguments); } catch (error) { inflight = Math.max(0, inflight - 1); throw error; }
        }
        return send.apply(this, arguments);
      });
      document.addEventListener("waitingforkey", (event) => {
        if (usable || waiting || !protectedName) return;
        const name = protectedName;
        const media = event.target;
        let rearms = 0;
        const expire = () => {
          if (inflight > 0 && rearms < 3) { rearms += 1; waiting = setTimeout(expire, \(waitingForKeyMilliseconds)); return; }
          waiting = 0;
          fail(name, "waiting-for-key");
        };
        waiting = setTimeout(expire, \(waitingForKeyMilliseconds));
        if (media && media.addEventListener) media.addEventListener("playing", () => { if (waiting) { clearTimeout(waiting); waiting = 0; } }, { once: true });
      }, true);
      const probe = function requestMediaKeySystemAccess(keySystem, configurations) {
        const result = original.call(this, keySystem, configurations);
        const name = String(keySystem);
        if (isProtected(name)) {
          result.then((access) => { granted = true; watchAccess(access, name); }, () => { setTimeout(() => { if (!granted) report(name, ""); }, 1500); });
        }
        return result;
      };
      Object.defineProperty(probe, "__cmuxProbe", { value: true });
      Object.defineProperty(probe, "toString", { value: () => original.toString() });
      Object.defineProperty(proto, "requestMediaKeySystemAccess", { value: probe, writable: true, configurable: true });
    })();
    """

    /// The media-world relay over a DevTools binding named ``channel``.
    static let relayScript = relayScript(post: "\(channel)(name)", ready: "typeof \(channel) === \"function\"")

    /// The media-world relay: reads ``attribute`` when ``event`` comes and reports the key system:
    /// `post` is the statement that sends `name`, `ready` the expression that says it can.
    static func relayScript(post: String, ready: String) -> String {
        """
        (() => {
          let tries = 0;
          const send = () => {
            const name = document.documentElement && document.documentElement.getAttribute("\(attribute)");
            if (!name) return;
            if (\(ready)) { \(post); return; }
            if (++tries < 40) setTimeout(send, 50);
          };
          document.addEventListener("\(event)", send, true);
        })();
        """
    }

    /// The key system a raw DevTools `Runtime.bindingCalled` of ``channel`` reports, nil for any
    /// other message.
    ///
    /// - Parameter json: One raw DevTools message.
    /// - Returns: The refused media, or nil.
    public static func refused(bindingCall json: String) -> BrowserProtectedMedia? {
        refused(bindingCall: DevToolsMessageHead(json: json))
    }

    /// The same check for a message whose head the relay already read.
    public static func refused(bindingCall head: DevToolsMessageHead) -> BrowserProtectedMedia? {
        guard head.method == "Runtime.bindingCalled", head.contains("\"\(channel)\""), let data = head.json.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              message["method"] as? String == "Runtime.bindingCalled",
              let params = message["params"] as? [String: Any], params["name"] as? String == channel,
              let payload = params["payload"] as? String else { return nil }
        return BrowserProtectedMedia(reported: payload)
    }

    /// The failure a page reported (a binding payload or a page channel post): `keySystem` (a
    /// refusal) or `keySystem|reason`. Nil when it is no key system name: empty or longer than 128
    /// characters. A reason that is not 1-40 of `[a-z0-9-]` reads as `license-unknown`.
    public init?(reported payload: String) {
        guard !payload.isEmpty, payload.count <= 128 else { return nil }
        let parts = payload.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let keySystem = parts.first, !keySystem.isEmpty else { return nil }
        guard parts.count == 2 else { self.init(keySystem: keySystem); return }
        let reason = parts[1]
        let valid = (1...40).contains(reason.count) && reason.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
        self.init(keySystem: keySystem, reason: valid ? reason : "license-unknown")
    }
}

extension BrowserProtectedMedia {
    /// The note a tab shows once it moved to WebKit for its protected media. One line at the toast's message width
    /// (``CmuxToastTunables/messageWidth``) at the Default text size: no settings path in it, which wrapped mid-path
    /// (T5 review). The learned note's button opens Settings at the learned sites row instead.
    public enum Notice: Equatable, Sendable {
        /// A site rule or an unlearned failure moved the tab.
        case reopened
        /// The failure's host was added to `browser.learnedWebKitSites`.
        case learned

        public var text: String {
            switch self {
            case .reopened:
                String(localized: "browser.protectedMedia.reopenedInWebKit", defaultValue: "Opened in WebKit, where this site’s media plays.",
                       bundle: .localizedModule)
            case .learned:
                String(localized: "browser.protectedMedia.learnedInWebKit", defaultValue: "This site now opens in WebKit, where its media plays.",
                       bundle: .localizedModule)
            }
        }

        /// The button that opens Settings at `browser.learnedWebKitSites`, where the person removes the site; nil for
        /// a note with nothing to undo there.
        public var settingsTitle: String? {
            switch self {
            case .reopened: nil
            case .learned: String(localized: "browser.protectedMedia.learnedSettings", defaultValue: "Settings", bundle: .localizedModule)
            }
        }
    }
}
