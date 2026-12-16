import Foundation

/// The workspace toast's copy for a tab the Mac would not open or close: one short,
/// plain line. The Mac's own reason (often internal, e.g. "cwd is refused: a remote
/// WebSocket connection may use only a known project or a configured webRoots folder")
/// never reaches the toast; it goes to the log as `detail`.
public struct TabNotice: Equatable, Sendable {
    /// What a new tab is, for a refused open: typed, so no sentence is built from a menu title
    /// (a translated "Neues Terminal" would have read "a neues terminal").
    public enum Subject: Equatable, Sendable {
        case agentChat, terminal, browser
    }

    /// A tab, pane or screen action that names its target: "Couldn't <verb> <title>." Each verb is
    /// its own catalog sentence, so every language words it whole.
    public enum Verb: String, Equatable, Sendable, CaseIterable {
        case close, rename, move, restart, archive, duplicate, fork
        case openTabIn, openTerminalFor, switchTo, split, openPaneBeside, zoom, unzoom, swap, pin, unpin
    }

    /// An action whose target is not a name ("Couldn't equalize the splits.").
    public enum Fixed: String, Equatable, Sendable, CaseIterable {
        case openNewScreen, openTabInGroup, equalizeSplits, undoLayoutChange, resizePane
    }

    public enum Action: Equatable, Sendable {
        /// Opening a tab of this kind.
        case open(Subject)
        /// Closing the tab named `title`.
        case close(title: String)
        /// Renaming the tab named `title`.
        case rename(title: String)
        /// Moving the tab named `title`.
        case move(title: String)
        /// A tab group action, by its menu title ("New Tab Group").
        case group(String)
        /// Another action on the thing named `title`: "Couldn't <verb> <title>."
        case other(verb: Verb, title: String)
        /// An action with no named target.
        case fixed(Fixed)
    }

    /// The one line the toast shows.
    public let text: String
    /// The Mac's reason, for the log.
    public let detail: String

    public init(action: Action, macName: String, reason: String) {
        detail = reason
        text = Self.text(action: action, macName: macName, reason: reason)
    }

    /// Why a request failed, from the Mac's or the link's wording.
    enum Cause: Equatable {
        case folderNotAllowed, offline, gone, notAllowed, other
    }

    static func cause(of reason: String) -> Cause {
        let r = reason.lowercased()
        func any(_ words: [String]) -> Bool { words.contains { r.contains($0) } }
        if any(["cwd", "webroots", "known project", "working directory", "folder is not allowed", "outside the allowed"]) { return .folderNotAllowed }
        if any(["offline", "not connected", "disconnected", "no connection", "timed out", "timeout", "unreachable", "link is down", "network connection was lost"]) { return .offline }
        if any(["no longer", "not found", "no such workspace", "unknown workspace", "workspace is gone"]) { return .gone }
        if any(["not_admitted", "not admitted", "unauthorized", "forbidden", "permission denied", "not allowed", "refused"]) { return .notAllowed }
        return .other
    }

    static func text(action: Action, macName: String, reason: String) -> String {
        let cause = cause(of: reason)
        switch (action, cause) {
        case (_, .offline): return PlainCopy.connectFirst(macName)
        case (_, .gone): return PlainCopy.workspaceGone(macName)
        case (.open(let subject), .folderNotAllowed):
            // An older Mac that still refused the folder: the Mac's refusal, never a phone
            // rule (T45, Aziz: "Everything should be allowed by default.").
            return didntOpenInFolder(subject, macName)
        case (.open(let subject), .notAllowed): return didntOpen(subject, macName)
        case (.open(let subject), _): return couldntOpen(subject, macName)
        case (.group(let title), _):
            return PlainCopy.text("mobile.tabs.notice.groupFailed",
                                  "\(title.replacingOccurrences(of: "…", with: "")) didn't work on \(macName).")
        case (.close(let title), _): return couldnt(.close, title)
        case (.rename(let title), _): return couldnt(.rename, title)
        case (.move(let title), _): return couldnt(.move, title)
        case (.other(let verb, let title), _): return couldnt(verb, title)
        case (.fixed(let fixed), _): return couldnt(fixed)
        }
    }

    static func didntOpenInFolder(_ subject: Subject, _ mac: String) -> String {
        switch subject {
        case .agentChat: PlainCopy.text("mobile.tabs.notice.didntOpenInFolder.agentChat", "\(mac) didn't open an agent chat in this folder.")
        case .terminal: PlainCopy.text("mobile.tabs.notice.didntOpenInFolder.terminal", "\(mac) didn't open a terminal in this folder.")
        case .browser: PlainCopy.text("mobile.tabs.notice.didntOpenInFolder.browser", "\(mac) didn't open a browser in this folder.")
        }
    }

    static func didntOpen(_ subject: Subject, _ mac: String) -> String {
        switch subject {
        case .agentChat: PlainCopy.text("mobile.tabs.notice.didntOpen.agentChat", "\(mac) didn't open an agent chat.")
        case .terminal: PlainCopy.text("mobile.tabs.notice.didntOpen.terminal", "\(mac) didn't open a terminal.")
        case .browser: PlainCopy.text("mobile.tabs.notice.didntOpen.browser", "\(mac) didn't open a browser.")
        }
    }

    static func couldntOpen(_ subject: Subject, _ mac: String) -> String {
        switch subject {
        case .agentChat: PlainCopy.text("mobile.tabs.notice.couldntOpen.agentChat", "Couldn't open an agent chat on \(mac).")
        case .terminal: PlainCopy.text("mobile.tabs.notice.couldntOpen.terminal", "Couldn't open a terminal on \(mac).")
        case .browser: PlainCopy.text("mobile.tabs.notice.couldntOpen.browser", "Couldn't open a browser on \(mac).")
        }
    }

    static func couldnt(_ verb: Verb, _ title: String) -> String {
        switch verb {
        case .close: PlainCopy.text("mobile.tabs.notice.couldnt.close", "Couldn't close \(title).")
        case .rename: PlainCopy.text("mobile.tabs.notice.couldnt.rename", "Couldn't rename \(title).")
        case .move: PlainCopy.text("mobile.tabs.notice.couldnt.move", "Couldn't move \(title).")
        case .restart: PlainCopy.text("mobile.tabs.notice.couldnt.restart", "Couldn't restart \(title).")
        case .archive: PlainCopy.text("mobile.tabs.notice.couldnt.archive", "Couldn't archive \(title).")
        case .duplicate: PlainCopy.text("mobile.tabs.notice.couldnt.duplicate", "Couldn't duplicate \(title).")
        case .fork: PlainCopy.text("mobile.tabs.notice.couldnt.fork", "Couldn't fork \(title).")
        case .openTabIn: PlainCopy.text("mobile.tabs.notice.couldnt.openTabIn", "Couldn't open a tab in \(title).")
        case .openTerminalFor: PlainCopy.text("mobile.tabs.notice.couldnt.openTerminalFor", "Couldn't open a terminal for \(title).")
        case .switchTo: PlainCopy.text("mobile.tabs.notice.couldnt.switchTo", "Couldn't switch to \(title).")
        case .split: PlainCopy.text("mobile.tabs.notice.couldnt.split", "Couldn't split \(title).")
        case .openPaneBeside: PlainCopy.text("mobile.tabs.notice.couldnt.openPaneBeside", "Couldn't open a pane beside \(title).")
        case .zoom: PlainCopy.text("mobile.tabs.notice.couldnt.zoom", "Couldn't zoom \(title).")
        case .unzoom: PlainCopy.text("mobile.tabs.notice.couldnt.unzoom", "Couldn't unzoom \(title).")
        case .swap: PlainCopy.text("mobile.tabs.notice.couldnt.swap", "Couldn't swap \(title).")
        case .pin: PlainCopy.text("mobile.tabs.notice.couldnt.pin", "Couldn't pin \(title).")
        case .unpin: PlainCopy.text("mobile.tabs.notice.couldnt.unpin", "Couldn't unpin \(title).")
        }
    }

    static func couldnt(_ fixed: Fixed) -> String {
        switch fixed {
        case .openNewScreen: PlainCopy.text("mobile.tabs.notice.couldnt.openNewScreen", "Couldn't open a new screen.")
        case .openTabInGroup: PlainCopy.text("mobile.tabs.notice.couldnt.openTabInGroup", "Couldn't open a tab in the group.")
        case .equalizeSplits: PlainCopy.text("mobile.tabs.notice.couldnt.equalizeSplits", "Couldn't equalize the splits.")
        case .undoLayoutChange: PlainCopy.text("mobile.tabs.notice.couldnt.undoLayoutChange", "Couldn't undo the layout change.")
        case .resizePane: PlainCopy.text("mobile.tabs.notice.couldnt.resizePane", "Couldn't resize the pane.")
        }
    }
}
