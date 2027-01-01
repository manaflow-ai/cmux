public import AppKit
import CmuxNextSettings
public import Foundation

/// The page command that opens a Cloud v2 chat's machine terminal or machine browser, as the chat header's Terminal
/// and Browser do (webviews acpmux `runSplitAction`): `cloudTool:terminal|<session>[|<command>]` and
/// `cloudTool:browser|<session>|<url>`. The page knows the machine's route (the bridge's `_meta["cmux.cloud"]`); the
/// App only names the chat and the tool, so every native way to open a terminal or browser from that chat (Ctrl-`,
/// Cmd-Shift-L, the palette, the menu bar, the pane toolbar, the New Tab page) ends in the header's one path.
public nonisolated struct AgentCloudToolCommand: Equatable, Sendable {
    /// The names a Cloud v2 chat's page lists in `pane.commandAvailability` while its tools open on its machine.
    public static let terminalName = "cloudTerminal"
    public static let browserName = "cloudBrowser"

    public var browser: Bool
    public var session: String
    /// The page a browser opens (http or https only); nil for the machine browser's blank tab, and for a terminal.
    public var url: URL?
    /// The command a terminal runs first in the machine's shell (a New Tab page's Run in Terminal); nil for a
    /// plain shell, and for a browser.
    public var typing: String?
    /// Optional header correlation travels in the tool name, never in the terminal command or URL.
    public var requestID: UUID?

    public init(browser: Bool, session: String, url: URL? = nil, typing: String? = nil, requestID: UUID? = nil) {
        self.requestID = requestID
        (self.browser, self.session, self.url, self.typing) = (browser, session, url, typing)
    }

    /// The command's wire text. A session id never holds `|`; a URL or a typed command may, and is the rest of
    /// the text. A typed command is one line: a line break would end it early in the shell.
    public var value: String {
        let suffix = requestID.map { ":" + $0.uuidString } ?? ""
        let head = "cloudTool:\(browser ? "browser" : "terminal")\(suffix)|\(session)"
        guard browser else {
            let line = typing?.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return line.isEmpty ? head : head + "|" + line
        }
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return head }
        return head + "|" + url.absoluteString
    }

    /// Older pages still open the tool. Their untagged responses cannot own a toggle.
    func value(for commands: Set<String>) -> String {
        guard requestID != nil, !commands.contains("cloudToolRequestID") else { return value }
        var legacy = self
        legacy.requestID = nil
        return legacy.value
    }

    /// The harness of a Cloud v2 chat (cloud-ts/apps/cmux-bridge `HARNESS_ID`).
    public static let harness = "cloud-v2"

    /// Whether a chat opens its tools on a Cloud v2 machine: its page lists them (`commands`), or acpmux reports the
    /// chat runs the Cloud v2 bridge (`harness`). The harness alone decides while a page that just connected has not
    /// listed its commands yet, so that moment never opens this Mac's shell for a chat that runs on a machine.
    public static func offered(by commands: Set<String>, harness: String? = nil) -> Bool {
        commands.contains(terminalName) || harness == Self.harness
    }
}

extension AgentPaneView {
    /// This chat is a Cloud v2 chat whose Terminal and Browser are its machine's (the page says so, per chat).
    public var offersCloudTools: Bool {
        guard model.newTab == nil, let session = model.sessionId else { return false }
        return AgentCloudToolCommand.offered(by: model.pageCommands, harness: model.transport.sessions.harness(of: session))
    }

    /// Opens the chat's machine terminal (`browser` false) or machine browser through the page, as its header button
    /// does; nil when this chat is no Cloud v2 chat, so the caller keeps its own route. The App's key router takes a
    /// shortcut before the pane's gesture monitor sees it, so the person's own key, click or menu choice is recorded
    /// here as the gesture the page's `tab.open` spends (``AgentPaneOpenTab/open(in:)``); a script's run records none,
    /// and opens nothing. A chat whose machine has no route yet asks its journal first (direct.ts `cloudV2Recall`) and
    /// says it is not connected, never opening this Mac's shell.
    /// `typing`: the command a terminal runs first in the machine's shell.
    public func openCloudTool(browser: Bool, url: URL? = nil, typing: String? = nil, byPerson: Bool = true, requestID: UUID? = nil, event: NSEvent? = NSApp.currentEvent) -> Bool? {
        guard offersCloudTools, let session = model.sessionId else { return nil }
        AgentPanePersonInput.record(model.transport.gestures, sources: eventSources, if: byPerson, event: event)
        let value = AgentCloudToolCommand(browser: browser, session: session, url: url, typing: typing, requestID: requestID).value(for: model.pageCommands)
        deliver([.command(value)], scripts: ["window.cmuxAcpmuxBridge?.command?.(\(JSONValue.string(value).compactText));"])
        return true
    }
}
