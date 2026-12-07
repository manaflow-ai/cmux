import CmuxEgress
import Foundation

/// A dev build link (`http://127.0.0.1:17320/<tag>`) clicked in an agent chat or a terminal, outside Home's cards.
/// The app's one link path (`CmuxAppLinks.open`) calls ``openClicked(_:otherTarget:explicit:fallback:)``: the dev
/// build opener opens the build (`POST /_cmux-hq/builds/<tag>/open`), so no browser tab opens. The opener
/// downloads the build when this Mac does not have it, and brings a running one to the front. When the opener
/// lacks that route (an older opener) or is not running, `fallback` opens the link where it went before.
public struct HomeDevBuildLink {
    /// The opener's root URL (tests: a stand-in opener).
    let base: URL

    public init() {
        base = HomeActionCards.openerBase
    }

    init(base: URL) {
        self.base = base
    }

    /// The build's tag when `url` is a dev build link, else nil.
    static func tag(_ url: URL) -> String? {
        HomeActionCards.devBuildTag(url.absoluteString)
    }

    /// The opener's open request for `tag`.
    static func openRequest(_ tag: String, base: URL) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent("_cmux-hq/builds/\(tag)/open"))
        request.httpMethod = "POST"
        request.setValue("open-build", forHTTPHeaderField: "X-Cmux-Hq-Control")
        return request
    }

    /// A click on a link: true when `url` is a dev build link and the opener was asked (``open(_:fallback:done:)``).
    /// False for any other link, and when the click asked for a browser: Shift-Command (`otherTarget`, the other
    /// browser) or a terminal's Option-click (`explicit`, the cmux browser).
    @MainActor
    public func openClicked(_ url: URL, otherTarget: Bool, explicit: Bool, fallback: @escaping @MainActor () -> Void) -> Bool {
        Self.openClicked(url, otherTarget: otherTarget, explicit: explicit) { open($0, fallback: fallback) }
    }

    @MainActor
    static func openClicked(_ url: URL, otherTarget: Bool, explicit: Bool, open: (String) -> Void) -> Bool {
        guard !otherTarget, !explicit, let tag = tag(url) else { return false }
        open(tag)
        return true
    }

    /// What a click does with the opener's answer.
    enum Outcome: Equatable {
        /// The opener opened the build or began its download.
        case opened
        /// An older opener (no open route) or no opener: the link opens as before.
        case fellBack
        /// The opener answered an error (a failed or superseded build); logged. Opening its page would start the
        /// same restore again.
        case failed
    }

    /// The outcome of an answer: an HTTP `status`, or `error` when none came.
    static func outcome(status: Int, error: URLError?) -> Outcome {
        if (200..<300).contains(status) { return .opened }
        if HomeDevBuildClient.isOlderOpener(status: status) { return .fellBack }
        if let error, [.cannotConnectToHost, .cannotFindHost].contains(error.code) { return .fellBack }
        return .failed
    }

    /// Asks the opener to open `tag`. `fallback` runs on the main actor when the opener has no open route or is
    /// not running. `done` (tests) runs after the answer.
    @MainActor
    func open(_ tag: String, fallback: @escaping @MainActor () -> Void, done: (@MainActor (Outcome) -> Void)? = nil) {
        let request = Self.openRequest(tag, base: base)
        // One request per click: its own session, released when the answer is in. The opener answers once the
        // build opened or its download began.
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.connectionProxyDictionary = [:]
        let session = CmuxEgress.session(site: "MessagesLabHome.HomeDevBuildLink", configuration: config)
        // task-owner: one open request per click; it ends with its response.
        Task { @MainActor in
            var status = 0, failure: URLError?
            do {
                let (_, response) = try await session.data(for: request)
                status = (response as? HTTPURLResponse)?.statusCode ?? 0
            } catch {
                failure = error as? URLError
            }
            session.finishTasksAndInvalidate()
            let outcome = Self.outcome(status: status, error: failure)
            switch outcome {
            case .opened: break
            case .fellBack:
                HomeDevBuildClient.log.notice("no dev build open route for \(tag, privacy: .public) (HTTP \(status)): opening the link")
                fallback()
            case .failed:
                HomeDevBuildClient.log.error("""
                    dev build opener did not open \(tag, privacy: .public): HTTP \(status), \
                    \(failure?.localizedDescription ?? "no error", privacy: .public)
                    """)
            }
            done?(outcome)
        }
    }
}
