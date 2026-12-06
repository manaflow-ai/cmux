import Foundation

/// The per-launch provider secret. Never printed: descriptions are redacted.
public nonisolated struct ProviderSecret: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: String
    public init(_ value: String) { self.value = value }
    public var description: String { "ProviderSecret(<redacted>)" }
    public var debugDescription: String { description }
}

/// A tab the app renders (`TabAnnounce` in cmux-browser-host provider.rs).
public nonisolated struct ProviderTabAnnounce: Hashable, Sendable {
    public var targetID: String
    /// `webkit` or `cef`.
    public var engine: String
    public var workspace: String
    public var profile: String
    public var url: String
    public var title: String
    public var visible: Bool
    /// View points per CSS px the tab's emulation applies (`inputScale`, cx-mogig); 1 for none.
    public var inputScale: Double
    /// The tab's emulation has touch on (`touch`, cx-3ny35).
    public var touch: Bool
    /// The tab is in an agent session's own in-memory store (`tabs.open {incognito: true}`): it closes with its session.
    public var incognito: Bool

    public init(targetID: String, engine: String, workspace: String, profile: String, url: String, title: String, visible: Bool,
                inputScale: Double = 1, touch: Bool = false, incognito: Bool = false) {
        self.targetID = targetID
        self.engine = engine
        self.workspace = workspace
        self.profile = profile
        self.url = url
        self.title = title
        self.visible = visible
        self.inputScale = inputScale
        self.touch = touch
        self.incognito = incognito
    }
}

/// An automation lease on a tab (`Lease` in provider.rs): the app shows it
/// as a "driven by" badge and never shows a lease it did not receive.
public nonisolated struct ProviderLease: Hashable, Sendable {
    public var session: String
    public var actor: String
    public var onBehalfOf: String?
    public var origin: String
    public var label: String
    public var sinceMs: UInt64
    /// The host's lease state (plans/cmux-next/automation-lease.md), passed
    /// through unchanged: the host owns the state machine, the app never
    /// interprets it, and a state this app does not know is kept as it is.
    public var state: String?
    /// The holder's cmux terminal (`term_…`) when its client named one, so the
    /// cursor takes that agent's presence color (cx-gg84). Display only.
    public var terminal: String?
    /// The holder has a call waiting for the person to hand the tab back (`paused` or `user_driving`):
    /// the hand-back pill shows the agent's request.
    public var waiting: Bool

    public init(session: String, actor: String, onBehalfOf: String? = nil, origin: String, label: String, sinceMs: UInt64,
                state: String? = nil, terminal: String? = nil, waiting: Bool = false) {
        self.session = session
        self.actor = actor
        self.onBehalfOf = onBehalfOf
        self.origin = origin
        self.label = label
        self.sinceMs = sinceMs
        self.state = state
        self.terminal = terminal
        self.waiting = waiting
    }
}
