#if os(iOS) && DEBUG
import CmuxMobileModel
import CmuxMobileTerminal
import UIKit

extension DemoDriver {
    /// The zsh tab of a workspace in one state of its link, `CMUX_MOBILE_DEMO_TERMINAL_STATE`,
    /// held from the page's first frame, with the page as a cold launch keeps it (its last
    /// frame) unless the state says none. The key row and the composer are whole in every one
    /// (TerminalComposerAlwaysUITests; Aziz, 2026-12-03: "the composer bar must always exist in
    /// its entire form"):
    /// - `cold` (the default): no session for the tab yet, its Mac's tree still coming (the
    ///   placeholder page a launch shows first);
    /// - `connecting`, `reattaching`, `offline`, `failed`: the tab's session in that state;
    /// - `attached`: attached, the live rows drawn over the kept frame;
    /// - `exited`: attached, its shell ended;
    /// - `skeleton`: connecting, with no kept frame (a terminal never opened on this phone);
    /// - `paged`: connecting, and paged away to another tab and back.
    func terminalStates() async {
        let state = ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_TERMINAL_STATE"] ?? "cold"
        let tabs = shell.terminalTabs
        let mac = "Demo Mac"
        switch state {
        case "cold":
            tabs.mockDataEnabled = false
        case "connecting", "skeleton", "paged":
            tabs.demoConnection = .connecting(mac: mac)
        case "reattaching":
            tabs.demoConnection = .reattaching(mac: mac)
        case "offline":
            tabs.demoConnection = .offline(mac: mac)
        case "failed":
            tabs.demoConnection = .failed(message: "Couldn't attach to the terminal on \(mac).")
        default:
            break
        }
        // The kept frame is the window's size, as a page's own still is.
        if state != "skeleton",
           let size = UIApplication.shared.connectedScenes.lazy.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first?.bounds.size,
           size.width > 0 {
            tabs.demoLastFrame = DemoKeptFrame.image(size: size, background: TerminalModel.pageBackground(macID: "mac-studio"))
        }
        if state == "exited", let w = shell.store.workspaces.firstIndex(where: { $0.id == "ws-cmux" }),
           let t = shell.store.workspaces[w].tabs.firstIndex(where: { $0.id == "t-zsh" }) {
            shell.store.workspaces[w].tabs[t].shellEnded = true
        }
        shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
        shell.tab = .workspaces
        await pause(0.6)
        guard let workspace = shell.store.workspace(id: "ws-cmux") else { return }
        shell.workspacesPath = [workspace]
        guard state == "paged" else { return }
        await pause(2.0)
        shell.store.requestOpen(tabID: "t-claude", in: "ws-cmux")
        await pause(1.5)
        shell.store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
    }
}

/// A page as a cold launch keeps it for the terminal state demos: the terminal's background
/// over the whole page and a few rows at its top, as `TerminalPageCapture` renders a kept frame
/// (its rows end at the composer's top; below them, the background).
enum DemoKeptFrame {
    static func image(size: CGSize, background: UIColor) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            background.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
            let prompt = UIColor(red: 0.35, green: 0.85, blue: 0.45, alpha: 1)
            let text = UIColor(white: 0.88, alpha: 1)
            let rows: [(String, UIColor)] = [
                ("~/Development/cmux $ git status", prompt),
                ("On branch feat-cmux-next", text),
                ("Your branch is up to date with 'origin/feat-cmux-next'.", text),
                ("", text),
                ("nothing to commit, working tree clean", text),
                ("~/Development/cmux $ ", prompt),
            ]
            for (index, row) in rows.enumerated() {
                // Below the top bar: the test reads the first row's green at 240 pt.
                let origin = CGPoint(x: 8, y: 240 + CGFloat(index) * 17)
                (row.0 as NSString).draw(at: origin, withAttributes: [.font: font, .foregroundColor: row.1])
            }
        }
    }
}
#endif
