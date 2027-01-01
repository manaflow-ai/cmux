import CmuxNextPages
import CmuxNextSettings
import Foundation

extension AgentPaneView {
    /// The pid a flicker line names for this pane's page: the WebKit WebContent process last seen at a
    /// finished load (the old host's, or the page host's ``PageWebView``), and 0 for a page that shows
    /// in Chromium, whose renderer pid the app does not know (the line then has no `pid`).
    package var flickerPid: Int32 {
        guard let page else { return knownWebContentPid }
        return page.showsChromium ? 0 : page.knownWebContentPid
    }

    /// The page host's `diag.flicker` batch (``AgentPageProvider/onFlicker``): the same three jobs as
    /// the old host's (``AgentPaneBridge``), through ``notePageFlicker(_:)``.
    func recordPageFlicker(_ params: JSONValue) {
        notePageFlicker(params.foundationObject as? [String: Any])
    }

    /// One `diag.flicker` batch from either page host (``AgentPageFlickerLog/route(_:focusLost:record:busy:)``):
    /// its focus losses to the focus log, its lines to the ring file (built here, written on the log's
    /// utility queue), and a long frame to app health as `busy`, so the health model holds a reload of a
    /// page whose thread still runs.
    func notePageFlicker(_ object: [String: Any]?) {
        AgentPageFlickerLog.route(
            object,
            focusLost: { forwardFocusLoss($0) },
            record: { flickerLog?.recordPage($0, page: AgentPageFlickerLog.pageName(self), pid: flickerPid) },
            busy: { page?.reportBusy() }
        )
    }

    /// The batch's `focus-lost` events (focusLossWatch.ts: a text input of the page lost the
    /// keyboard with no key or click) to the app's focus log, as `key=value` words.
    func forwardFocusLoss(_ params: [String: Any]?) {
        guard let onPageFocusLost, let events = params?["events"] as? [Any] else { return }
        for case let event as [String: Any] in events where event["kind"] as? String == "focus-lost" {
            let words = event.filter { $0.key != "kind" && $0.key != "at" }.sorted { $0.key < $1.key }
                .map { "\($0.key)=\(String(describing: $0.value).prefix(32))" }
            onPageFocusLost(window, (["page=\(AgentPageFlickerLog.pageName(self))"] + words).joined(separator: " "))
        }
    }
}
