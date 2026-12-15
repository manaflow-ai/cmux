import Foundation

/// A widget the person made: what they asked for, the script an agent wrote for it,
/// and the state its controls keep (a scoreboard's counts).
public struct AgentWidgetSpec: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    /// The person's own words, shown on the widget's card and sent again on edits.
    public var prompt: String
    public var source: String
    /// A SF Symbol for the widget picker and the gallery.
    public var symbol: String
    /// Minutes between timeline entries; at least 5 (WidgetKit budgets refreshes anyway).
    public var refreshMinutes: Int
    public var createdAt: Date
    public var updatedAt: Date
    public var state: WidgetValue
    /// Set when the script ran past its deadline: it is not run again until edited.
    public var disabledReason: String?
    /// The starter it came from, when it did.
    public var starterID: String?

    public init(
        id: String = UUID().uuidString,
        name: String,
        prompt: String,
        source: String,
        symbol: String = "square.grid.2x2",
        refreshMinutes: Int = 15,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        state: WidgetValue = .object([:]),
        disabledReason: String? = nil,
        starterID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.prompt = prompt
        self.source = source
        self.symbol = symbol
        self.refreshMinutes = max(5, refreshMinutes)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.state = state
        self.disabledReason = disabledReason
        self.starterID = starterID
    }
}

/// The sizes a widget draws at; the script reads `ctx.family`.
public enum AgentWidgetFamily: String, Codable, Sendable, CaseIterable, Identifiable {
    case small, medium, large, circular, rectangular, inline

    public var id: String { rawValue }

    /// Points on a 402-wide iPhone (17 Pro), what `ctx.width`/`ctx.height` report and the
    /// app's previews draw at.
    public var size: CGSize {
        switch self {
        case .small: CGSize(width: 170, height: 170)
        case .medium: CGSize(width: 364, height: 170)
        case .large: CGSize(width: 364, height: 382)
        case .circular: CGSize(width: 76, height: 76)
        case .rectangular: CGSize(width: 172, height: 76)
        case .inline: CGSize(width: 257, height: 26)
        }
    }

    public var isAccessory: Bool {
        switch self {
        case .circular, .rectangular, .inline: true
        default: false
        }
    }

    public var title: String {
        switch self {
        case .small: String(localized: "Small", bundle: .module)
        case .medium: String(localized: "Medium", bundle: .module)
        case .large: String(localized: "Large", bundle: .module)
        case .circular: String(localized: "Lock Circle", bundle: .module)
        case .rectangular: String(localized: "Lock Rectangle", bundle: .module)
        case .inline: String(localized: "Lock Inline", bundle: .module)
        }
    }
}

/// The cmux data a widget script reads at refresh (`cmux.workspaces()` and friends).
/// The app writes it whenever its lists change; the widget extension only reads it.
public struct CmuxWidgetSnapshot: Codable, Sendable, Hashable {
    public struct Workspace: Codable, Sendable, Hashable {
        public var id: String
        public var name: String
        public var mac: String
        public var branch: String?
        public var pullRequest: PullRequest?
        public var unread: Int
        public var agents: Int
        public var updatedAt: Date?

        public init(id: String, name: String, mac: String, branch: String? = nil, pullRequest: PullRequest? = nil, unread: Int = 0, agents: Int = 0, updatedAt: Date? = nil) {
            self.id = id
            self.name = name
            self.mac = mac
            self.branch = branch
            self.pullRequest = pullRequest
            self.unread = unread
            self.agents = agents
            self.updatedAt = updatedAt
        }
    }

    public struct PullRequest: Codable, Sendable, Hashable {
        public var number: Int
        public var title: String
        /// open, draft, merged, closed
        public var state: String
        /// passing, failing, pending, none
        public var checks: String
        public var url: String?

        public init(number: Int, title: String, state: String, checks: String, url: String? = nil) {
            self.number = number
            self.title = title
            self.state = state
            self.checks = checks
            self.url = url
        }
    }

    public struct Agent: Codable, Sendable, Hashable {
        public var id: String
        public var name: String
        /// claude, codex, chief, other
        public var kind: String
        /// running, waiting (needs the person), idle, done, failed
        public var state: String
        public var workspace: String?
        public var mac: String?
        public var lastMessage: String?
        public var updatedAt: Date?
        /// `cmux://` link that opens it.
        public var url: String?

        public init(id: String, name: String, kind: String, state: String, workspace: String? = nil, mac: String? = nil, lastMessage: String? = nil, updatedAt: Date? = nil, url: String? = nil) {
            self.id = id
            self.name = name
            self.kind = kind
            self.state = state
            self.workspace = workspace
            self.mac = mac
            self.lastMessage = lastMessage
            self.updatedAt = updatedAt
            self.url = url
        }
    }

    public struct Notification: Codable, Sendable, Hashable {
        public var id: String
        public var title: String
        public var body: String
        /// question, permission, completed, failed, info
        public var kind: String
        public var at: Date
        public var url: String?
        /// The Mac's name, as `Workspace.mac`; set on the ones a Mac's widget slice brought
        /// (PROTOCOL.md "Widget push"), nil on the app's own.
        public var mac: String?

        public init(id: String, title: String, body: String, kind: String, at: Date, url: String? = nil, mac: String? = nil) {
            self.id = id
            self.title = title
            self.body = body
            self.kind = kind
            self.at = at
            self.url = url
            self.mac = mac
        }
    }

    public struct Answer: Codable, Sendable, Hashable {
        public var text: String
        public var at: Date
        public var agent: String?

        public init(text: String, at: Date, agent: String? = nil) {
            self.text = text
            self.at = at
            self.agent = agent
        }
    }

    public var takenAt: Date
    /// Whether the phone was signed in with at least one Mac when it was taken.
    public var connected: Bool
    public var macs: [String]
    public var workspaces: [Workspace]
    public var agents: [Agent]
    public var notifications: [Notification]
    /// Agent answers to `cmux.ask`, by prompt.
    public var answers: [String: Answer]

    public init(takenAt: Date = Date(), connected: Bool = false, macs: [String] = [], workspaces: [Workspace] = [], agents: [Agent] = [], notifications: [Notification] = [], answers: [String: Answer] = [:]) {
        self.takenAt = takenAt
        self.connected = connected
        self.macs = macs
        self.workspaces = workspaces
        self.agents = agents
        self.notifications = notifications
        self.answers = answers
    }

    public static let empty = CmuxWidgetSnapshot(takenAt: .distantPast)
}

/// A `cmux.ask` a script made that has no fresh answer yet; the app answers it the next
/// time it runs and reloads the widgets.
public struct WidgetAskRequest: Codable, Sendable, Hashable {
    public var prompt: String
    public var maxAgeMinutes: Int
    public var widgetID: String

    public init(prompt: String, maxAgeMinutes: Int, widgetID: String) {
        self.prompt = prompt
        self.maxAgeMinutes = maxAgeMinutes
        self.widgetID = widgetID
    }
}
