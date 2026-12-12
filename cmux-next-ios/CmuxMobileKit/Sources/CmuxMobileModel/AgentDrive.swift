import Foundation

/// An agent driving something outside its own tab right now: an iPhone or simulator (iPhone Use),
/// the Mac's screen (Computer Use) or a browser. The Mac's daemon says it with its live agent presence
/// (`agent-presence-changed`, `agent-presence-v1`: `activity` `phone_use`, `computer_use`, `browsing`),
/// the same report that draws the Mac sidebar's drive indicator (`SidebarPresence.Activity.drive`).
/// Memory only: a presence is never saved, so a relaunch never shows a drive that ended meanwhile.
public struct AgentDrive: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        /// iPhone Use: an agent's `ip_*` tool or phone action acts on a phone the Mac sees.
        case phone
        /// Computer Use on the Mac.
        case screen
        case browser

        /// The kind an `agent-presence-changed` activity drives; nil for quieter work (thinking,
        /// editing, ...), a cleared presence, and an activity this phone does not know (a newer
        /// Mac's): an unknown value is never an error.
        public init?(activity: String?) {
            switch activity {
            case "phone_use": self = .phone
            case "computer_use": self = .screen
            case "browsing": self = .browser
            default: return nil
            }
        }

        /// The glyph a row draws beside the line.
        public var systemImage: String {
            switch self {
            case .phone: "iphone"
            case .screen: "cursorarrow.motionlines"
            case .browser: "globe"
            }
        }
    }

    /// What one terminal's presence says it drives, kept by surface until the Mac clears it.
    public struct Report: Hashable, Sendable {
        public var kind: Kind
        /// The adapter id (`claude`, `codex`, ...), when the Mac names it.
        public var agent: String?

        public init(kind: Kind, agent: String? = nil) {
            self.kind = kind
            self.agent = agent
        }
    }

    public var kind: Kind
    /// The tab the agent runs in.
    public var tabID: String
    /// The agent's harness (`claude`, `codex`, ...), when known.
    public var harness: String?
    /// The acpmux session of the agent chat that drives, nil for a terminal agent. Stop ends its
    /// turn (`session/cancel`), which ends its iPhone Use with it; a terminal agent stops in its terminal.
    public var chatSession: String?

    public init(kind: Kind, tabID: String, harness: String? = nil, chatSession: String? = nil) {
        self.kind = kind
        self.tabID = tabID
        self.harness = harness
        self.chatSession = chatSession
    }

    /// The phone can stop it: an agent chat's turn. A terminal agent's stops in its terminal.
    public var canStop: Bool { chatSession != nil }

    /// The agent's name ("Claude", "Codex"), nil when the Mac did not name it.
    public var agentName: String? {
        guard let harness, !harness.isEmpty else { return nil }
        return WorkspaceTab(id: tabID, kind: .agent, title: "", harness: harness).agentName
    }

    /// The row's line: "Claude is using an iPhone", "An agent is using an iPhone" (and the same for
    /// Computer Use and a browser).
    public var line: String {
        switch (kind, agentName) {
        case (.phone, let name?):
            String(localized: "mobile.agentDrive.phone.named", defaultValue: "\(name) is using an iPhone", bundle: .module)
        case (.phone, nil):
            String(localized: "mobile.agentDrive.phone", defaultValue: "An agent is using an iPhone", bundle: .module)
        case (.screen, let name?):
            String(localized: "mobile.agentDrive.screen.named", defaultValue: "\(name) is using the Mac", bundle: .module)
        case (.screen, nil):
            String(localized: "mobile.agentDrive.screen", defaultValue: "An agent is using the Mac", bundle: .module)
        case (.browser, let name?):
            String(localized: "mobile.agentDrive.browser.named", defaultValue: "\(name) is using a browser", bundle: .module)
        case (.browser, nil):
            String(localized: "mobile.agentDrive.browser", defaultValue: "An agent is using a browser", bundle: .module)
        }
    }

    /// The row menu's Stop for it.
    public var stopTitle: String {
        switch kind {
        case .phone: String(localized: "mobile.agentDrive.stop.phone", defaultValue: "Stop Agent Using iPhone", bundle: .module)
        case .screen, .browser: String(localized: "mobile.agentDrive.stop", defaultValue: "Stop Agent", bundle: .module)
        }
    }
}

extension Workspace {
    /// The drive a row shows: iPhone Use first (what this phone's person most needs to see), then
    /// Computer Use, then a browser.
    public var shownDrive: AgentDrive? {
        agentDrives.first { $0.kind == .phone } ?? agentDrives.first { $0.kind == .screen } ?? agentDrives.first
    }

    /// The agent driving a phone here, if any.
    public var phoneDrive: AgentDrive? { agentDrives.first { $0.kind == .phone } }
}

extension WorkspaceCreator {
    /// Stop on a drive (the row menu): the agent chat's turn stops (`session/cancel`), which ends the
    /// tools it was running, its iPhone Use included. The Mac's own Stop (`phone.stopAgents`) is an app
    /// action the phone's link cannot run; a chat's cancel is what the phone already sends for Stop.
    public func stopDrive(_ drive: AgentDrive, in workspace: Workspace) async {
        guard let session = drive.chatSession, let chats = backend as? any AgentChatsBackend else { return }
        let chat = AgentChatListing(id: session, title: nil, harness: drive.harness ?? "agent", cwd: workspace.directory,
                                    status: "running", updatedAt: nil, archived: false)
        do {
            try await chats.stopAgentChat(chat, on: workspace.macID)
        } catch {
            onManageFailure?(workspace, String(localized: "mobile.agentDrive.stop.failed", defaultValue: "Couldn't stop the agent",
                                               bundle: .module), Self.message(error))
        }
    }
}
