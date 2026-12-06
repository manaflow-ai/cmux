import CmuxEgress
import Foundation

/// A dev build link (`http://127.0.0.1:17320/<tag>`) clicked anywhere outside Home's cards: an agent chat,
/// a terminal, a Markdown page. The app's one link path (`CmuxAppLinks`, ``openClicked(_:otherTarget:fallback:)``) asks the dev build opener to open
/// the build (`POST /_cmux-hq/builds/<tag>/open`), so no browser tab opens. The opener downloads the build when
/// this Mac does not have it, and brings a running one to the front. When the opener lacks that route (an older
/// opener) or does not answer, `fallback` opens the link where it went before.
public struct HomeDevBuildLink {
    public init() {}
    /// The build's tag when `url` is a dev build link, else nil.
    public static func tag(_ url: URL) -> String? {
        HomeActionCards.devBuildTag(url.absoluteString)
    }

    /// The opener's open request for `tag`.
    static func openRequest(_ tag: String, base: URL) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent("_cmux-hq/builds/\(tag)/open"))
        request.httpMethod = "POST"
        request.setValue("open-build", forHTTPHeaderField: "X-Cmux-Hq-Control")
        return request
    }

    /// A click on a dev build link outside Home: true when `url` is one and the opener was asked (``open(_:base:fallback:done:)``);
    /// false for any other link, and for Shift-Command (`otherTarget`: the person asked for the other browser).
    @MainActor
    public static func openClicked(_ url: URL, otherTarget: Bool, fallback: @escaping @MainActor () -> Void) -> Bool {
        openClicked(url, otherTarget: otherTarget) { open($0, fallback: fallback) }
    }

    @MainActor
    static func openClicked(_ url: URL, otherTarget: Bool, open: (String) -> Void) -> Bool {
        guard !otherTarget, let tag = tag(url) else { return false }
        open(tag)
        return true
    }

    /// Asks the opener to open `tag`. `fallback` runs on the main actor when the opener refuses the route,
    /// answers an error, or is not running. `done` (tests) runs after either.
    @MainActor
    public static func open(_ tag: String, base: URL? = nil, fallback: @escaping @MainActor () -> Void,
                            done: (@MainActor (_ openedByOpener: Bool) -> Void)? = nil) {
        let request = openRequest(tag, base: base ?? HomeActionCards.openerBase)
        // One request per click: its own session, released when the answer is in.
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.connectionProxyDictionary = [:]
        let session = CmuxEgress.session(site: "MessagesLabHome.HomeDevBuildLink", configuration: config)
        // task-owner: one open request per click; it ends with its response.
        Task { @MainActor in
            let answer = try? await session.data(for: request)
            session.finishTasksAndInvalidate()
            let status = (answer?.1 as? HTTPURLResponse)?.statusCode ?? 0
            let opened = (200..<300).contains(status)
            if !opened {
                HomeDevBuildClient.log.notice("dev build opener did not open \(tag, privacy: .public) (HTTP \(status)): opening the link")
                fallback()
            }
            done?(opened)
        }
    }
}
