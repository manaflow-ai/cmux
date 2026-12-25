/// Whether a keep-awake setting applies off, only on adapter power, or also on battery.
public nonisolated enum KeepAwakePowerMode: String, CaseIterable, Equatable, Sendable {
    case off
    case pluggedIn
    case always
}

/// Live `sessions.keepAwake*` and `phone.keepAwake*` values read by ``KeepAwakeService``
/// without depending on `CmuxNextSettings`.
public nonisolated struct KeepAwakeSettings: Equatable, Sendable {
    public var agents: KeepAwakePowerMode
    public var commands: Bool
    public var phone: KeepAwakePowerMode
    public var phoneWhileConnected: Bool

    public static let fallback = KeepAwakeSettings(agents: .pluggedIn, commands: false, phone: .pluggedIn, phoneWhileConnected: false)

    public init(agents: KeepAwakePowerMode = .pluggedIn, commands: Bool = false,
                phone: KeepAwakePowerMode = .pluggedIn, phoneWhileConnected: Bool = false) {
        self.agents = agents
        self.commands = commands
        self.phone = phone
        self.phoneWhileConnected = phoneWhileConnected
    }
}

/// Whether this Mac holds off idle system sleep, from who asks (the action,
/// working agents, long terminal commands, phone access) and the power source. Free of AppKit and
/// IOKit so the rule is tested on its own.
nonisolated struct KeepAwakePolicy: Equatable, Sendable {
    /// The Keep Mac Awake action is on. The person asked, so it holds on battery too.
    var manual = false
    /// An agent on this Mac runs a turn.
    var agentsWorking = false
    /// `sessions.keepAwake`.
    var agents: KeepAwakePowerMode = .pluggedIn
    /// Local terminal commands that keep the Mac awake now (Rust `keep_awake_plan`).
    var commandsRunning = 0
    /// `sessions.keepAwakeForCommands`: those commands count, as `agents` allows.
    var commands = false
    /// iPhone connections (`mobile.allowIPhoneConnections`) are on for a signed-in account that has
    /// allowed at least one phone on this Mac (``IPhoneHostService/updateKeepAwake()``).
    var iPhoneServing = false
    /// `phone.keepAwake`.
    var phone: KeepAwakePowerMode = .pluggedIn
    /// The battery provides power (false on adapter power and on a Mac with no battery).
    var onBattery = false
    /// A phone is linked to this Mac now, or its last link ended under two minutes ago
    /// (``IPhoneHostService``'s grace, so a phone that relinks after a network change finds it awake).
    var phoneLinked = false
    /// `phone.keepAwakeWhileConnected`: a linked phone holds on battery too.
    var phoneWhileConnected = false

    var holds: Bool {
        manual || agentsHold || phoneHolds
    }

    /// The setting behind the hold, for the menu bar line to open: agents and commands first, then
    /// phones; nil when only the Keep Mac Awake action holds, or nothing does.
    var setting: String? {
        if agentsHold { return "sessions.keepAwake" }
        if phoneHolds { return phoneChoiceHolds ? "phone.keepAwake" : "phone.keepAwakeWhileConnected" }
        return nil
    }

    private var agentsHold: Bool {
        (agentsWorking || countedCommands > 0) && Self.allows(agents, onBattery: onBattery)
    }

    /// The terminal commands that keep the Mac awake now: none while their setting is off or
    /// `sessions.keepAwake` does not allow it on this power source (the menu bar's count).
    var countedCommands: Int {
        commands && Self.allows(agents, onBattery: onBattery) ? commandsRunning : 0
    }

    private var phoneHolds: Bool {
        iPhoneServing && (phoneChoiceHolds || (phoneWhileConnected && phoneLinked))
    }

    /// `phone.keepAwake` allows the hold on the current power source.
    private var phoneChoiceHolds: Bool {
        Self.allows(phone, onBattery: onBattery)
    }

    /// Whether a keep-awake choice applies on the current power source.
    static func allows(_ choice: KeepAwakePowerMode, onBattery: Bool) -> Bool {
        switch choice {
        case .off: false
        case .pluggedIn: !onBattery
        case .always: true
        }
    }
}
