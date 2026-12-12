import CmuxNextActions
import CmuxNextBrowser
public import Foundation
import os

/// One log line per browser tab the app asks the daemon for, naming who asked: the call site, and the action
/// run's origin and view permission (`none`: no run, e.g. a browser-host `tabs.open`). A blank tab nobody asked
/// for is found by its caller (Leo 2026-12-10: "randomly, a white new tab in our built in browwser sometimes
/// opens ... idk why"). Only the URL's scheme and host, never its path or query.
public nonisolated struct BrowserTabOpenLog {
    public nonisolated init() {}
    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "browser-tab-open")

    /// The run is the action run in progress (``ActionRunScope/current``), nil outside one.
    public static func log(url: String, activate: Bool, profile: String?, caller: String) {
        let run = ActionRunScope.current.map { (origin: "\($0.origin)", allowsViewChange: $0.allowsViewChange) }
        let text = line(url: url, activate: activate, profile: profile, run: run, caller: caller)
        logger.notice("\(text, privacy: .public)")
    }

    /// The line `log` writes.
    public static func line(url: String, activate: Bool, profile: String?, run: (origin: String, allowsViewChange: Bool)?,
                            caller: String) -> String {
        let place: String
        if url.isEmpty || BrowserNewTabPage.isNewTabPage(url) {
            place = "blank"
        } else if let parsed = URL(string: url), let scheme = parsed.scheme {
            place = "\(scheme)://\(parsed.host ?? "")"
        } else {
            place = "?"
        }
        let view = run.map { $0.allowsViewChange ? "allowed" : "refused" } ?? "no-run"
        return "browser tab open caller=\(caller) origin=\(run?.origin ?? "none") view=\(view) url=\(place) "
            + "activate=\(activate) profile=\(profile ?? "-")"
    }
}
