/// Keep-awake policy choice for agents or phones (`off`, `pluggedIn`, `always`).
public nonisolated enum KeepAwakeChoice: String, CaseIterable, Equatable, Sendable { case off, pluggedIn, always }

/// Snapshot of keep-awake settings read from `SettingsController` on the main actor.
public nonisolated struct KeepAwakeSettings: Equatable, Sendable {
    public var agents: KeepAwakeChoice, commands: Bool, phone: KeepAwakeChoice, phoneWhileConnected: Bool
    public init(agents: KeepAwakeChoice = .pluggedIn, commands: Bool = false, phone: KeepAwakeChoice = .pluggedIn, phoneWhileConnected: Bool = false) { (self.agents, self.commands, self.phone, self.phoneWhileConnected) = (agents, commands, phone, phoneWhileConnected) }
}

/// Whether this Mac holds off idle system sleep, from who asks and the power source.
nonisolated struct KeepAwakePolicy: Equatable, Sendable {
    var manual = false, agentsWorking = false, agents: KeepAwakeChoice = .pluggedIn, commandsRunning = 0, commands = false
    var iPhoneServing = false, phone: KeepAwakeChoice = .pluggedIn, onBattery = false, phoneLinked = false, phoneWhileConnected = false

    var holds: Bool { manual || agentsHold || phoneHolds }
    var setting: String? { agentsHold ? "sessions.keepAwake" : (phoneHolds ? (phoneChoiceHolds ? "phone.keepAwake" : "phone.keepAwakeWhileConnected") : nil) }
    private var agentsHold: Bool { (agentsWorking || countedCommands > 0) && Self.allows(agents, onBattery: onBattery) }
    var countedCommands: Int { commands && Self.allows(agents, onBattery: onBattery) ? commandsRunning : 0 }
    private var phoneHolds: Bool { iPhoneServing && (phoneChoiceHolds || (phoneWhileConnected && phoneLinked)) }
    private var phoneChoiceHolds: Bool { Self.allows(phone, onBattery: onBattery) }

    static func allows(_ choice: KeepAwakeChoice, onBattery: Bool) -> Bool {
        switch choice { case .off: false; case .pluggedIn: !onBattery; case .always: true }
    }
}
