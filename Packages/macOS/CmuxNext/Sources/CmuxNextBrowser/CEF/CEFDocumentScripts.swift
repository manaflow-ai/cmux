import Foundation

/// The scripts every Chromium document gets at its start, and the channels they report on: one
/// list for both ways of installing them. Before fork API 29 each tab installs them over its
/// DevTools session (`Page.addScriptToEvaluateOnNewDocument`, `Runtime.addBinding`); from fork API
/// 29 the runtime installs them once for every browser in the renderer (`cmux_shim_add_document_script`,
/// `cmux_shim_add_page_channel`), so no tab needs a DevTools session (`CEFForkFeatures.rendererPaths`).
nonisolated struct CEFDocumentScripts: Equatable, Sendable {
    /// One document-start script.
    struct Script: Equatable, Sendable {
        /// The isolated world it runs in; "" for the page's own world.
        var world: String
        var source: String
        /// Every frame, cross-origin ones included; false for the main frame only.
        var allFrames: Bool
    }

    /// How a script reports on `channel`: a DevTools binding of that name, or the fork's `cmuxPost`.
    enum Post: Equatable, Sendable {
        case binding
        case pageChannel

        /// The statement that posts `value` on `channel`.
        func send(_ channel: String, _ value: String) -> String {
            switch self {
            case .binding: "\(channel)(\(value))"
            case .pageChannel: "cmuxPost('\(channel)', \(value))"
            }
        }

        /// The expression that says the channel exists yet.
        func ready(_ channel: String) -> String {
            switch self {
            case .binding: "typeof \(channel) === 'function'"
            case .pageChannel: "typeof cmuxPost === 'function'"
            }
        }
    }

    /// The media hub: observer (media world), page actions recorder, hidden sound recorder, page busy recorder and the
    /// protected media probe (page world), protected media relay (media world); the web notification wrapper (page
    /// world) and its relay (media world), main frame only.
    var media: [Script]
    /// The email verification detector and the one-time code field watcher (their own world, main frame).
    var verification: [Script]
    /// The first contentful paint report (its own world, main frame); the page-channel path only:
    /// the DevTools path reads Page.lifecycleEvent instead (`CEFFirstPaintBridge`).
    var firstPaint: [Script]
    /// The settled scroll report (its own world, main frame); the page-channel path only: a fork
    /// without it keeps the position measured when the person leaves the app and at quit.
    var scrollReport: [Script]
    /// Whether an AI chat site answers (its own world, main frame); the page-channel path only, like
    /// `scrollReport`: a fork without it shows no chat busy mark.
    var chatBusy: [Script]
    /// The Chrome Web Store's install buttons say cmux, not Chrome (its own world, main frame;
    /// the script returns at once on every other page).
    var webStoreLabels: [Script]

    init(post: Post) {
        let mediaChannel = BrowserMediaState.channel
        let protectedChannel = BrowserProtectedMedia.channel
        let notificationChannel = BrowserWebNotificationScript.channel
        media = [
            Script(world: BrowserMediaState.world,
                   source: BrowserMediaState.observerScript(post: post.send(mediaChannel, "JSON.stringify(message)"), ready: post.ready(mediaChannel)),
                   allFrames: true),
            Script(world: "", source: BrowserMediaState.actionsScript, allFrames: true),
            Script(world: "", source: BrowserMediaState.hiddenSoundScript, allFrames: true),
            Script(world: "", source: BrowserPageBusy.recorderScript, allFrames: true),
            // A refused Widevine request reopens the tab in WebKit (BrowserProtectedMedia).
            Script(world: "", source: BrowserProtectedMedia.probeScript, allFrames: true),
            Script(world: BrowserMediaState.world,
                   source: BrowserProtectedMedia.relayScript(post: post.send(protectedChannel, "name"), ready: post.ready(protectedChannel)),
                   allFrames: true),
            // Notifications show as cmux banners for an allowed site (BrowserWebNotificationScript).
            Script(world: "", source: BrowserWebNotificationScript.pageScript, allFrames: false),
            Script(world: BrowserMediaState.world,
                   source: BrowserWebNotificationScript.relayScript(post: post.send(notificationChannel, "report"),
                                                                    ready: post.ready(notificationChannel)),
                   allFrames: false),
        ]
        let verifyChannel = VerificationPageScripts.channel
        verification = [Script(world: VerificationPageScripts.world,
                               source: VerificationPageScripts.detectorScript(post: post.send(verifyChannel, "JSON.stringify(report)"),
                                                                              ready: post.ready(verifyChannel)),
                               allFrames: false),
                        Script(world: VerificationPageScripts.world,
                               source: OneTimeCodeFieldScript.watcherScript(post: post.send(verifyChannel, "JSON.stringify(report)"),
                                                                            ready: post.ready(verifyChannel)),
                               allFrames: false)]
        let paintChannel = BrowserFirstPaintScript.channel
        firstPaint = post == .pageChannel
            ? [Script(world: BrowserFirstPaintScript.world,
                      source: BrowserFirstPaintScript.source(post: post.send(paintChannel, "String(report)"), ready: post.ready(paintChannel)),
                      allFrames: false)]
            : []
        let scrollChannel = BrowserScrollReportScript.channel
        scrollReport = post == .pageChannel
            ? [Script(world: BrowserScrollReportScript.world,
                      source: BrowserScrollReportScript.source(post: post.send(scrollChannel, "String(y)"), ready: post.ready(scrollChannel)),
                      allFrames: false)]
            : []
        let chatChannel = BrowserChatBusyScript.channel
        chatBusy = post == .pageChannel
            ? [Script(world: BrowserChatBusyScript.world,
                      source: BrowserChatBusyScript.source(post: post.send(chatChannel, "state"), ready: post.ready(chatChannel)),
                      allFrames: false)]
            : []
        webStoreLabels = [Script(world: BrowserWebStoreLabels.world, source: BrowserWebStoreLabels.source, allFrames: false)]
    }

    /// Every script, in install order.
    var all: [Script] { media + verification + firstPaint + scrollReport + chatBusy + webStoreLabels }

    /// Installs every script and channel for every browser (fork API 29). Returns the names the
    /// shim refused (empty when all went in).
    @MainActor func installInRenderer(_ shim: CEFShimLibrary) -> [String] {
        guard let addPageChannel = shim.addPageChannel, let addDocumentScript = shim.addDocumentScript else { return ["shim has no renderer paths"] }
        var refused: [String] = []
        for channel in CEFPageMessage.Channel.allCases where addPageChannel(channel.world, channel.name) != 1 {
            refused.append("channel \(channel.name)")
        }
        for (index, script) in all.enumerated() where addDocumentScript(script.world, script.source, script.allFrames ? 1 : 0, 1) != 1 {
            refused.append("script \(index) (\(script.world.isEmpty ? "page" : script.world))")
        }
        return refused
    }
}
