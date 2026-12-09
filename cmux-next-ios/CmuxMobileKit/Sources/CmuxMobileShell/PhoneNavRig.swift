#if os(iOS) && DEBUG
import CmuxMobileModel
import CmuxMobileNotifications
import CmuxMobileWorkspaces
import Foundation
import OSLog
import UIKit

private let rigLog = Logger(subsystem: "dev.cmux.mobile", category: "nav-rig")

/// DEBUG-only (compiled out of Release): moves the running app the way a person does, from
/// outside the process, for fleet rigs on a simulator no tap tool reaches (an ios-live pair's
/// phone lives in its own `simctl --set`, which AXe and XCUITest cannot target, and
/// `simctl openurl cmux://…` stops at the system's "Open in cmux?" prompt).
///
/// The rig writes one command to `tmp/cmux-nav-rig` in the app's data container, then posts the
/// Darwin notification `dev.cmux.mobile.nav-rig` (`simctl spawn UDID notifyutil -p …`). Each runs
/// through the path the matching control uses:
/// - `open URL`: a cmux link, as a tapped notification or a link opens it (NotificationRouter)
/// - `notify TAB_ID`: a terminal notification for that tab tapped (the route its push gives)
/// - `tab home|workspaces|feed|settings`: the bottom tab bar
/// - `pop`: back out of the open workspace to the Workspaces list
/// - `grid 1|0`, `activate TAB_ID`, `newtab OPTION_ID`, `exit`: the open workspace's own
///   controls (WorkspaceDemoDirector)
/// - `files TAB_ID 1|0`: the terminal page's Files and Links sheet over it
/// - `palette 1|0`, `newchat 1|0`, `chats 1|0`: the command palette, New Agent Chat With… and the
///   Chats list pushed over the open workspace
/// - `face TAB_ID chat|terminal`: a Claude Code or Codex terminal tab's Show Chat / Show Terminal
/// - `rename TAB_ID 1|0`, `sharing 1|0`: the tab's Rename sheet, the Screen Sharing sheet
/// - `share 1|0`: the shell's share sheet (a workspace's Share)
/// - `faceid 1|0`: Settings → Require Face ID
/// - `fgopen URL`: a cmux link opened as the app next comes to the foreground, as a notification
///   tapped while the app is in the background opens it
/// - `tabs`: logs the live terminal pages' tab ids (for `files`)
///
/// A TAB_ID may be the phone's tab id or the Mac's `tab_` link id (the rig reads the Mac's).
@MainActor
enum PhoneNavRig {
    static let signal = "dev.cmux.mobile.nav-rig"
    private static weak var shell: ShellModel?
    private static var observing = false
    /// `fgopen`'s link, opened as the app next enters the foreground.
    private static var foregroundLink: CmuxLink?

    static func attach(_ shell: ShellModel) {
        self.shell = shell
        guard !observing else { return }
        observing = true
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { PhoneNavRig.runPending() } }
        }, signal as CFString, nil, .deliverImmediately)
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                                               queue: .main) { _ in
            MainActor.assumeIsolated {
                guard let link = PhoneNavRig.foregroundLink else { return }
                PhoneNavRig.foregroundLink = nil
                NotificationRouter.shared.open(link: link)
            }
        }
    }

    private static var commandFile: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cmux-nav-rig")
    }

    private static func runPending() {
        guard let text = try? String(contentsOf: commandFile, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: commandFile)
        for line in text.split(separator: "\n") {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            rigLog.notice("nav-rig: \(line, privacy: .public) -> \(run(line), privacy: .public)")
        }
    }

    private static func run(_ line: String) -> String {
        guard let shell else { return "no shell" }
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let argument = parts.count > 1 ? parts[1] : ""
        let director = WorkspaceDemoDirector.shared
        switch parts[0] {
        case "open":
            guard let url = URL(string: argument), let link = CmuxLink(url: url) else { return "not a cmux link" }
            NotificationRouter.shared.open(link: link)
        case "notify":
            // A terminal notification tapped: the route its push gives (`NotificationRoute(userInfo:)`).
            let id = phoneTabID(argument, shell)
            guard let ws = shell.store.workspaces.first(where: { $0.tabs.contains { $0.id == id } }) else { return "no tab \(argument)" }
            NotificationRouter.shared.set(NotificationRoute(kind: PushKind.terminal.rawValue, mac: ws.macID, workspaceID: ws.id, tabID: id))
        case "tab":
            guard let tab = RootTab(rawValue: argument) else { return "no tab \(argument)" }
            shell.tab = tab
        case "pop":
            guard !shell.workspacesPath.isEmpty else { return "no workspace open" }
            shell.workspacesPath.removeLast()
        case "grid": director.post(.showGrid(argument != "0"))
        case "activate": director.post(.activate(phoneTabID(argument, shell)))
        case "newtab": director.post(.newTab(argument))
        case "exit": director.post(.exit)
        case "palette": director.post(.palette(argument != "0"))
        case "newchat": director.post(.agentChooser(argument != "0"))
        case "chats": director.post(.agentChats(argument != "0"))
        case "face":
            let words = argument.split(separator: " ").map(String.init)
            guard let id = words.first.map({ phoneTabID($0, shell) }) else { return "face needs a tab" }
            director.post(.chatFace(id, words.dropFirst().first != "terminal"))
        case "rename":
            let words = argument.split(separator: " ").map(String.init)
            guard let id = words.first.map({ phoneTabID($0, shell) }) else { return "rename needs a tab" }
            director.post(.rename(id, words.dropFirst().first != "0"))
        case "sharing": director.post(.screenSharing(argument != "0"))
        case "share": shell.shareURL = argument == "0" ? nil : ShellModel.ShareItem(url: URL(string: "https://cmux.com")!)
        case "faceid": shell.settings.requireFaceID = argument != "0"
        case "fgopen":
            guard let url = URL(string: argument), let link = CmuxLink(url: url) else { return "not a cmux link" }
            foregroundLink = link
        case "files":
            let words = argument.split(separator: " ").map(String.init)
            guard let id = words.first.map({ phoneTabID($0, shell) }), let model = shell.terminalTabs.model(forTabID: id) else {
                return "no terminal \(argument)"
            }
            model.showArtifacts = words.dropFirst().first != "0"
        case "tabs":
            return shell.store.workspaces.flatMap { ws in ws.tabs.map { "\(ws.id)/\($0.id)=\($0.linkIDs?.tab ?? "-")" } }
                .joined(separator: " ")
        default: return "unknown"
        }
        return "ok"
    }

    /// The phone's id of a tab named by the Mac's `tab_` link id (else the id as given).
    private static func phoneTabID(_ id: String, _ shell: ShellModel) -> String {
        guard id.hasPrefix("tab_") else { return id }
        return shell.store.workspaces.lazy.flatMap(\.tabs).first { $0.linkIDs?.tab == id }?.id ?? id
    }
}
#endif
