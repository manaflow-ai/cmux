public import CmuxNextActions
public import CmuxNextPhone

/// iPhone Use around every phone action: an agent's run (the cmux MCP server's `ip_*` and `app_phone_*` tools, an
/// agent chat's CLI) asks ``IPhoneUseSession`` first, which applies `iphoneUse.mode`, the saved and session
/// approvals and the person's Stop, and asks the person when the rules say so; then the action runs with the real
/// phone driver the run named (`driver`), and the phone shows as driven (tab banner, sidebar, menu bar). A person's
/// own run (palette, tab, menu) passes untouched.
@MainActor
public struct PhoneAgentGate {
    public init() {}
    /// What each phone action does with the phone. Actions not listed (recording, feedback, logs, Stop) are the
    /// person's tools or touch no screen, and pass.
    static func access(_ id: ActionID) -> IPhoneUseAccess? {
        switch id.rawValue {
        case "phone.list", "phone.status": .discover
        case "phone.screenshot", "phone.ui", "phone.show": .look
        case "phone.tap", "phone.doubleTap", "phone.longPress", "phone.swipe", "phone.drag", "phone.type", "phone.key",
             "phone.button", "phone.openURL", "phone.launch", "phone.install", "phone.paste", "phone.appearance",
             "phone.location", "phone.locale", "phone.rotate", "phone.boot", "phone.shutdown":
            .act
        default: nil
        }
    }

    /// The agent behind `invocation` (MCP, an agent chat, Home, or a CLI run in a cmux terminal), nil for a person's run.
    public static func agent(_ invocation: ActionInvocation) -> IPhoneUseAgent? {
        if let session = invocation.callerAgentSession { return IPhoneUseAgent(session: "chat:\(session)") }
        if invocation.callerHomeChat { return IPhoneUseAgent(session: "home") }
        if invocation.origin == .mcp { return IPhoneUseAgent(session: invocation.callerTerminal.map { "terminal:\($0)" } ?? "mcp") }
        // A CLI or script run in a cmux terminal may be the agent running there: it is gated like one (a person in
        // that terminal answers the question once for the session).
        if let terminal = invocation.callerTerminal, invocation.origin == .cli || invocation.origin == .script {
            return IPhoneUseAgent(session: "terminal:\(terminal)")
        }
        return nil
    }

    /// Whether `invocation` may answer an iPhone Use question or change saved approvals. SECURITY: the person's own
    /// run in the app, their shell outside any cmux terminal, or their phone (a remote client); never an agent (MCP,
    /// an agent chat, Home) nor anything run in a cmux terminal or page, where an agent could approve its own request.
    public static func mayAnswer(_ invocation: ActionInvocation) -> Bool {
        guard agent(invocation) == nil, invocation.callerTerminal == nil, invocation.callerApp == nil else { return false }
        if invocation.isPersonsOwnRun { return true }
        return invocation.origin == .cli || invocation.origin == .remote
    }

    /// The driver the run named (`driver`): only bluetooth, iPhone Use's one public way (the owner, 2026-12-11).
    /// No run may pick xctest or mirroring; another word throws.
    static func driver(_ invocation: ActionInvocation) throws -> IPhoneDriverKind? {
        guard let name = invocation["driver"]?.stringValue, !name.isEmpty else { return nil }
        guard let kind = IPhoneDriverKind(rawValue: name.lowercased()), kind == .bluetooth else {
            throw PhoneError.unsupported(mode: .device, what: "the driver \(name) (iPhone Use drives real phones over Bluetooth only)")
        }
        return kind
    }

    /// Runs `body` for action `id` under iPhone Use's rules. A named `driver` becomes the phone's driver from now on
    /// (``IPhoneDriverRegistry/prefer(_:for:)``).
    static func run<T>(_ id: ActionID, _ invocation: ActionInvocation, _ phones: PhoneService,
                       _ body: @escaping @MainActor () async throws -> T) async throws -> T {
        let kind = try driver(invocation)
        let agent = agent(invocation)
        let access = access(id)
        let needsDevice = kind != nil || (agent != nil && access != nil && (access != .discover || invocation["device"] != nil))
        let device = needsDevice ? try await PhoneActionArgs.device(invocation, phones) : nil
        if let kind, let device, device.mode == .device { phones.drivers.prefer(kind, for: device.id.raw) }
        if let agent, let access, let device {
            try await phones.iPhoneUse.authorize(device.id, phoneName: device.name, agent: agent, access: access)
            // Shown as it starts (the banner, and the ripple where it touches), not after it settles.
            if access == .act { phones.iPhoneUse.noteAction(device.id, phoneName: device.name, agent: agent, touch: touch(invocation)) }
        }
        return try await body()
    }

    /// Where a run's `x`,`y` (or a swipe's start) touched, for the tab's ripple; a run aimed at an `element` notes its
    /// point itself once resolved (``PhoneActionArgs/point(_:_:_:)``).
    static func touch(_ invocation: ActionInvocation) -> PhonePoint? {
        if let x = try? PhoneActionArgs.number(invocation, "x"), let y = try? PhoneActionArgs.number(invocation, "y") {
            return PhonePoint(x: x, y: y)
        }
        if let x = try? PhoneActionArgs.number(invocation, "fromX"), let y = try? PhoneActionArgs.number(invocation, "fromY") {
            return PhonePoint(x: x, y: y)
        }
        return nil
    }
}
