import CmuxNextCompat
import Foundation
import os

/// The media hub's scripts in a Chromium page (`BrowserMediaState+Scripts`),
/// through the DevTools protocol, so neither the fork nor the shim changes:
/// the observer runs in its own isolated world on every new document and
/// calls that world's `cmuxMedia` binding, whose calls arrive as
/// `Runtime.bindingCalled` events (`cmux_shim_devtools_watch_events`, kept
/// on through `CEFAgentRelay.mediaListens`, which hands them here first);
/// the action recorder runs in the page's world.
///
/// Without `Runtime.enable` (which would stream every console message of
/// every tab, and which pages can detect) a binding reaches only worlds
/// that exist when it is added. So the bridge adds it again each time a
/// document commits, once that document's world exists; the observer holds
/// its report until the binding appears.
final class CEFMediaBridge {
    /// Weak: the tab owns this bridge; after it is gone every entry point returns.
    private weak var tab: CEFTab?
    private var observation: ObservationLoop?
    /// The committed document the binding was last added for.
    private var boundDocument: (url: URL?, phase: BrowserLoadPhase)?
    /// Serializes off-main media report JSON decodes so frame updates apply in arrival order.
    private var pendingMediaTask: Task<Void, Never>?

    init(tab: CEFTab) { self.tab = tab }

    /// The tab's browser exists (`CEFAgentRelay.browserAttached`).
    func attach(_ browser: Int32) {
        guard let tab else { return }
        tab.agentRelay.mediaListens = true
        // Blink runs new-document scripts only while the Page domain is on; its events are a few
        // per navigation. The scripts are the same list the renderer path installs (`CEFDocumentScripts`).
        let scripts = CEFDocumentScripts(post: .binding).media.map { script -> (String, [String: Any]) in
            var params: [String: Any] = ["source": script.source, "runImmediately": true]
            if !script.world.isEmpty { params["worldName"] = script.world }
            return ("Page.addScriptToEvaluateOnNewDocument", params)
        }
        let calls: [(String, [String: Any])] = [("Page.enable", [:])] + scripts + Self.bindings
        run(calls, browser)
        observation = ObservationLoop { [weak self] in self?.documentChanged() }
    }

    /// The media world's bindings: the media report, the protected-media refusal and the web notification.
    private static var bindings: [(String, [String: Any])] {
        [BrowserMediaState.channel, BrowserProtectedMedia.channel, BrowserWebNotificationScript.channel].map {
            ("Runtime.addBinding", ["name": $0, "executionContextName": BrowserMediaState.world])
        }
    }

    /// A document committed or finished: its world exists now.
    private func documentChanged() {
        guard let tab else { return }
        let state = tab.state
        guard state.phase == .committed || state.phase == .finished, let browser = tab.browserID else { return }
        let document = (url: state.url, phase: state.phase)
        guard boundDocument.map({ $0.url != document.url || $0.phase != document.phase }) ?? true else { return }
        boundDocument = document
        run(Self.bindings, browser)
    }

    private func run(_ calls: [(String, [String: Any])], _ browser: Int32) {
        // `CEFTab.runtime` is `unowned`, so it is read here, on the caller's turn while the runtime
        // is known alive, and held for the Task. `[weak tab]` guards the tab and never the runtime
        // behind it: a Task still draining after the runtime was destroyed read a dangling
        // `tab.runtime` and trapped in `swift_unownedRetainStrong`, which aborts the process in
        // `swift_abortRetainUnowned` rather than failing one call, so a test job that hit it stopped
        // reporting part-way through. Same shape as `CEFFirstPaintBridge.attach`.
        guard let tab else { return }
        let runtime = tab.runtime
        Task { [weak tab] in
            for (method, params) in calls {
                guard let tab, tab.browserID == browser else { return }
                do {
                    _ = try await runtime.devTools(browser, method: method, params: params)
                } catch {
                    runtime.logger.info("media hub: \(method, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    /// A `Runtime.bindingCalled` of the media binding: applies the page's
    /// report. False for every other message (the agent relay's).
    func handle(_ head: DevToolsMessageHead) -> Bool {
        if let refused = BrowserProtectedMedia.refused(bindingCall: head) {
            tab?.emit(.protectedMediaUnavailable(refused))
            return true
        }
        // Canonical Chromium wire order: match `params.name` without parsing JSON on the main actor,
        // then decode the outer envelope and inner payload off main.
        if Self.hasCanonicalBindingPrefix(head.json, binding: BrowserWebNotificationScript.channel) {
            let json = head.json
            deliverNotification { await Self.parseNotificationBinding(json) }
            return true
        }
        if Self.hasCanonicalBindingPrefix(head.json, binding: BrowserMediaState.channel) {
            let json = head.json
            enqueueMediaParse { await Self.parseMediaBinding(json) }
            return true
        }
        if let payload = Self.payload(of: head, binding: BrowserWebNotificationScript.channel) {
            notified(payload)
            return true
        }
        guard let params = Self.bindingParams(of: head, binding: BrowserMediaState.channel) else { return false }
        if let payload = params["payload"] as? String { report(payload) }
        return true
    }

    /// One frame's media report (a binding call's payload, or a page channel post): untrusted JSON,
    /// `{frame, report}` (``BrowserMediaState/frameReport(json:)``).
    func report(_ payload: String) {
        enqueueMediaParse { await Self.parseMediaPayload(payload) }
    }

    /// A refused protected media request: the key system's name, untrusted.
    func refused(_ payload: String) {
        guard let refused = BrowserProtectedMedia(reported: payload) else { return }
        tab?.emit(.protectedMediaUnavailable(refused))
    }

    /// A notification the main frame made (`BrowserWebNotificationScript`): untrusted JSON. It
    /// becomes a banner only when the tab's site has notifications allowed in the prompt bar's
    /// store, read for the page showing now, so a page cannot post for another site.
    func notified(_ payload: String) {
        deliverNotification { await Self.parseNotificationPayload(payload) }
    }

    private func enqueueMediaParse(_ parse: @escaping @Sendable () async -> (frame: String, media: BrowserMediaState?)?) {
        guard tab != nil else { return }
        let previous = pendingMediaTask
        // task-owner: serialized per-bridge media JSON decode; drops once drained or when bridge/tab deallocates
        pendingMediaTask = Task { [weak self] in
            _ = await previous?.value
            guard let parsed = await parse(), let self, let tab = self.tab else { return }
            tab.machine.apply(.mediaChanged(parsed.media, frame: parsed.frame))
            tab.keepAudioMute(after: parsed.media)
        }
    }

    private func deliverNotification(_ parse: @escaping @Sendable () async -> BrowserWebNotificationScript.Posted?) {
        guard let tab, let origin = tab.state.url.flatMap(PageInfoSite.origin(of:)) else { return }
        let store = tab.sitePermissions
        // task-owner: one-shot notification decode and permission check; guarded weakly by tab
        Task { [weak tab] in
            guard let posted = await parse() else { return }
            await store.whenLoaded()
            guard let tab, store.setting(.notifications, for: origin) == .allow,
                  tab.state.url.flatMap(PageInfoSite.origin(of:)) == origin else { return }
            let site = BrowserWebNotificationScript.site(of: origin)
            tab.emit(.webNotification(BrowserWebNotification(title: posted.title, body: posted.body, site: site) { [weak tab] in
                guard let tab else { return }
                Task {
                    let script = await Self.notificationClickScript(id: posted.id)
                    _ = try? await tab.evaluate(script, world: .page, gesture: .cmux)
                }
            }))
        }
    }

    private static func hasCanonicalBindingPrefix(_ json: String, binding: String) -> Bool {
        let prefix = #"{"method":"Runtime.bindingCalled","params":{"name":""# + binding + "\""
        guard json.utf8.starts(with: prefix.utf8) else { return false }
        let after = json.utf8.index(json.utf8.startIndex, offsetBy: prefix.utf8.count)
        guard after < json.utf8.endIndex else { return false }
        let next = json.utf8[after]
        return next == UInt8(ascii: ",") || next == UInt8(ascii: "}")
    }

    @concurrent nonisolated private static func parseMediaPayload(_ payload: String) async -> (frame: String, media: BrowserMediaState?)? {
        BrowserMediaState.frameReport(json: payload)
    }

    @concurrent nonisolated private static func parseMediaBinding(_ json: String) async -> (frame: String, media: BrowserMediaState?)? {
        guard let payload = decodeBindingPayload(json, binding: BrowserMediaState.channel) else { return nil }
        return BrowserMediaState.frameReport(json: payload)
    }

    @concurrent nonisolated private static func parseNotificationPayload(_ payload: String) async -> BrowserWebNotificationScript.Posted? {
        BrowserWebNotificationScript.posted(json: payload)
    }

    @concurrent nonisolated private static func parseNotificationBinding(_ json: String) async -> BrowserWebNotificationScript.Posted? {
        guard let payload = decodeBindingPayload(json, binding: BrowserWebNotificationScript.channel) else { return nil }
        return BrowserWebNotificationScript.posted(json: payload)
    }

    @concurrent nonisolated private static func notificationClickScript(id: String) async -> String {
        BrowserWebNotificationScript.clickScript(id: id)
    }

    private nonisolated static func decodeBindingPayload(_ json: String, binding: String) -> String? {
        guard let data = json.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              message["method"] as? String == "Runtime.bindingCalled",
              let params = message["params"] as? [String: Any], params["name"] as? String == binding else { return nil }
        return params["payload"] as? String
    }

    /// The payload of a `Runtime.bindingCalled` of `binding`, nil for any other message.
    private static func payload(of head: DevToolsMessageHead, binding: String) -> String? {
        bindingParams(of: head, binding: binding)?["payload"] as? String
    }

    /// The params of a `Runtime.bindingCalled` of `binding`, nil for any other message. The one
    /// parse of a binding call's message, shared by every binding this bridge answers.
    private static func bindingParams(of head: DevToolsMessageHead, binding: String) -> [String: Any]? {
        guard head.method == "Runtime.bindingCalled", head.contains("\"\(binding)\""), let data = head.json.data(using: .utf8),
              // main-actor-ok: one binding call already matched by method and name: a page's notification payload, a few fields, per call.
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              message["method"] as? String == "Runtime.bindingCalled",
              let params = message["params"] as? [String: Any], params["name"] as? String == binding else { return nil }
        return params
    }
}

extension CEFTab: BrowserAudioMuting {
    public func setAudioMuted(_ muted: Bool) {
        machine.apply(.audioMutedChanged(muted))
        applyAudioMute()
        Task { await media(.muteTab(state.isAudioMuted)) }
    }

    /// Chromium's own mute of the browser (`WebContents::SetAudioMuted`, Chrome's Mute site): every
    /// sound of the page, Web Audio and out-of-process frames too, which the media script cannot
    /// reach. A browser made later (`attach`) hears it there.
    func applyAudioMute() {
        guard let browserID else { return }
        runtime.shim?.setAudioMuted?(browserID, state.isAudioMuted ? 1 : 0)
    }
}
