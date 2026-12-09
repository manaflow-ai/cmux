#if os(iOS) && DEBUG
import CmuxMobileBrowserStream
import CmuxMobileModel
import CmuxMobileTerminal
import UIKit

extension DemoDriver {
    /// `-cmux-mobile-demo ws-terminal-tabs` (TerminalTabDockUITests): the strip workspace
    /// (`CMUX_MOBILE_MOCK_STRIP=1`, its five terminal tabs among agents and a page) opened on one
    /// terminal tab, each terminal in a link state of its own, with the page as a cold launch keeps
    /// it: Aziz's workspace of several terminals where one tab, not yet attached, showed no key row
    /// and no composer (2026-12-04: "im unable to see the compsoer bar on oaritcular tabs").
    ///
    /// - `CMUX_MOBILE_DEMO_TERMINAL_TAB`: the tab it opens on (default `t-strip-solo`).
    /// - `CMUX_MOBILE_DEMO_TERMINAL_STATE`: every terminal's state (`ws-terminal-states`' names;
    ///   default `attached`, the mock shell's own).
    /// - `CMUX_MOBILE_DEMO_TAB_STATES`: a tab's own state over that, `t-strip-solo=connecting,...`.
    /// - `CMUX_MOBILE_DEMO_TAB_SCRIPT`: link changes later, `SECONDS:TAB=STATE;...` from the open
    ///   (a reconnect: `8:t-strip-solo=attached`). `SECONDS:*=live` is the Mac's tree arriving after
    ///   a cold launch: every placeholder page (`cold`) gets its session in place, as
    ///   `liveDataChanged` swaps a placeholder host for the live one (the mock shell, held in its
    ///   tab's state).
    /// - `CMUX_MOBILE_DEMO_STREAMED_BROWSER`: the page (and any browser tab made here) is the Mac's
    ///   browser streamed, from a synthetic Mac (`BrowserEventsDemoTransport` scenes: `resize`, a
    ///   page at the phone's size; `keyboard`, the same page focusing a field every few seconds),
    ///   with its key bar over the keyboard: Aziz's browser tab whose key bar stayed up over the
    ///   terminal he switched to (2026-12-04).
    func terminalTabs() async {
        let env = ProcessInfo.processInfo.environment
        if let scene = env["CMUX_MOBILE_DEMO_STREAMED_BROWSER"], !scene.isEmpty {
            let transport = BrowserEventsDemoTransport(scene: scene)
            StreamedBrowserDirectory.shared.opener = { transport }
        }
        let tabs = shell.terminalTabs
        let mac = "Demo Mac"
        let all = env["CMUX_MOBILE_DEMO_TERMINAL_STATE"] ?? "attached"
        if all == "cold" { tabs.mockDataEnabled = false }
        // Attached is the mock shell's own state: nothing held.
        tabs.demoConnection = all == "attached" ? nil : Self.demoLinkState(all, mac: mac)
        for (tab, state) in Self.demoTabStates(env["CMUX_MOBILE_DEMO_TAB_STATES"] ?? "") {
            if let link = Self.demoLinkState(state, mac: mac) { tabs.demoConnections[tab] = link }
        }
        // The kept frame is the window's size, as a page's own still is.
        if all != "skeleton",
           let size = UIApplication.shared.connectedScenes.lazy.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first?.bounds.size,
           size.width > 0 {
            tabs.demoLastFrame = DemoKeptFrame.image(size: size, background: TerminalModel.pageBackground(macID: "mac-studio"))
        }
        let start = env["CMUX_MOBILE_DEMO_TERMINAL_TAB"] ?? "t-strip-solo"
        shell.store.requestOpen(tabID: start, in: "ws-strip")
        shell.tab = .workspaces
        await pause(0.6)
        guard let workspace = shell.store.workspace(id: "ws-strip") else { return }
        shell.workspacesPath = [workspace]
        var elapsed = 0.0
        for step in Self.demoTabScript(env["CMUX_MOBILE_DEMO_TAB_SCRIPT"] ?? "") {
            if step.at > elapsed { await pause(step.at - elapsed) }
            elapsed = max(elapsed, step.at)
            if step.tab == "*", step.state == "live" {
                tabs.sessionProvider = { _, _ in MockTerminalSession() }
                tabs.hasLiveSession = { _, _ in true }
                tabs.liveDataChanged()
                continue
            }
            guard let link = Self.demoLinkState(step.state, mac: mac) else { continue }
            tabs.model(forTabID: step.tab)?.demoConnection(link)
        }
    }

    /// A demo's state name as a link state (nil: an unknown name).
    static func demoLinkState(_ name: String, mac: String) -> TerminalConnectionState? {
        switch name {
        case "connecting", "skeleton", "paged": .connecting(mac: mac)
        case "reattaching": .reattaching(mac: mac)
        case "offline": .offline(mac: mac)
        case "failed": .failed(message: "Couldn't attach to the terminal on \(mac).")
        case "attached": .attached
        default: nil
        }
    }

    /// `TAB=STATE,TAB=STATE`.
    static func demoTabStates(_ spec: String) -> [(tab: String, state: String)] {
        spec.split(separator: ",").compactMap { pair in
            let parts = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        }
    }

    /// `SECONDS:TAB=STATE;...`, in time order.
    static func demoTabScript(_ spec: String) -> [(at: Double, tab: String, state: String)] {
        spec.split(separator: ";").compactMap { item -> (Double, String, String)? in
            let timed = item.split(separator: ":", maxSplits: 1)
            guard timed.count == 2, let at = Double(timed[0].trimmingCharacters(in: .whitespaces)),
                  let change = demoTabStates(String(timed[1])).first else { return nil }
            return (at, change.tab, change.state)
        }.sorted { $0.0 < $1.0 }
    }
}
#endif
