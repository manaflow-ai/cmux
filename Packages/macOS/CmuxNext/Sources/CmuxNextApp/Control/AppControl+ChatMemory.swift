import AppKit
import CmuxNextAgentPane
import CmuxNextBrowser

extension AppControl {
    /// `agent.chat.memory`'s Chromium half: each given chat page's renderer process pid, by the page's
    /// `ObjectIdentifier`. The helpers are listed once per call (their argv is cached per pid), and each
    /// page maps through its Chromium view to its renderer client ids, as `renderers.list` does. Before
    /// this, every Chromium chat read `pid: null`, so `cmux app perf doctor` had no per-chat row on a
    /// NIGHTLY that shows chats in Chromium.
    static func chromiumPids(_ views: [AgentPaneView], services: AppServices?) -> [ObjectIdentifier: Int32] {
        guard let services, !views.isEmpty else { return [:] }
        let cef = services.cache.cef
        let helpers = ChromiumHelperProcess.list()
        var out: [ObjectIdentifier: Int32] = [:]
        for view in views {
            if let pid = cef.rendererPid(showing: view.focusTarget, helpers: helpers) { out[ObjectIdentifier(view)] = pid }
        }
        return out
    }
}
