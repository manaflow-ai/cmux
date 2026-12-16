import CmuxNextCompat
import Darwin
import Foundation

/// One question for the person: may this program do this.
public struct ControlConsentQuestion: Sendable, Equatable {
    public var program: ControlCallerProgram
    public var identity: ControlProgramIdentity
    public var use: ControlSensitiveUse
    /// What the request asked for: its method, or its action's id.
    public var request: String

    public init(program: ControlCallerProgram, identity: ControlProgramIdentity, use: ControlSensitiveUse, request: String) {
        self.program = program
        self.identity = identity
        self.use = use
        self.request = request
    }
}

/// The person's answer to a ``ControlConsentQuestion``.
public enum ControlConsentAnswer: String, Sendable {
    case allowed
    case declined
    case timedOut = "timed_out"
}

/// Holds a sensitive request (``ControlSensitiveTier``) until the person says yes for the program behind it, and
/// answers the rest at once. The router asks it before the request's own deadline starts, so a request waits for the
/// person's answer as `remoteLayer.open` does; the cmux CLI keeps waiting while the app answers its pings.
///
/// - A request from inside the app (no connection) is never held.
/// - cmux's own code (``ControlRealCaller/ownCode(_:)``) is never held.
/// - ``ControlSensitiveLevel/outsideCallers``: a program started inside cmux (an agent in a cmux terminal) is not
///   held; one from outside is.
/// - ``ControlSensitiveLevel/allCallersExceptOwnCode``: every program is held, inside cmux too.
///
/// A held program passes when the person allowed it before (``ControlProgramApprovals``, by its signature), else cmux
/// asks on its card. A program the person declined is refused without a card for ``declineMemory``, so asking cannot
/// wear the person down. A program with no signature cmux could remember it by is refused with the reason; so is a
/// request cmux cannot trace to a program.
public final class ControlConsentGate: Sendable {
    /// The real caller on a connection; nil when the connection is gone.
    public let caller: @Sendable (ControlConnectionID) -> ControlRealCaller?
    public let approvals: ControlProgramApprovals
    /// Asks the person (the app's card); a test's stand-in answers at once. Nil until the app can ask: a request
    /// that needs an answer is refused meanwhile.
    public let ask: (@Sendable (ControlConsentQuestion) async -> ControlConsentAnswer)?
    /// How long a decline answers a program's repeat of the same question.
    public let declineMemory: Duration
    /// A DEBUG build a test script launched headless (``headlessTestLaunch``): nothing is held.
    public let holdsNothing: Bool
    private let declined = Mutex<[String: ContinuousClock.Instant]>([:])

    public init(caller: @escaping @Sendable (ControlConnectionID) -> ControlRealCaller?, approvals: ControlProgramApprovals,
                declineMemory: Duration = .seconds(120), holdsNothing: Bool = false,
                ask: (@Sendable (ControlConsentQuestion) async -> ControlConsentAnswer)?) {
        self.caller = caller
        self.approvals = approvals
        self.declineMemory = declineMemory
        self.holdsNothing = holdsNothing
        self.ask = ask
    }

    /// Nil when `request` may run; else why not.
    public func refusal(for request: ControlRequest, connection: ControlConnectionID, catalog: ControlCatalog) async -> ControlError? {
        guard connection != .inProcess, !holdsNothing else { return nil }
        let needs = ControlSensitiveTier().needs(for: request, catalog: catalog)
        guard !needs.isEmpty else { return nil }
        let asked = Self.asked(request)
        guard let caller = caller(connection) else { return Self.unidentified(asked) }
        for need in needs {
            if let refusal = await refusal(need, caller: caller, asked: asked) { return refusal }
        }
        return nil
    }

    private func refusal(_ need: ControlSensitiveNeed, caller: ControlRealCaller, asked: String) async -> ControlError? {
        let program: ControlCallerProgram
        switch caller {
        case .ownCode:
            return nil
        case .terminalCommand:
            return need.level == .outsideCallers ? nil : Self.terminalCommand(asked)
        case .unidentified:
            return Self.unidentified(asked)
        case .program(let found):
            program = found
        }
        if need.level == .outsideCallers, program.insideCmux { return nil }
        guard let identity = program.identity else { return Self.unsigned(program, asked: asked) }
        if approvals.allows(identity, need.use) { return nil }
        let memory = identity.key + "/" + need.use.rawValue
        if let at = declined.withLock({ $0[memory] }), ContinuousClock.now - at < declineMemory {
            return Self.refused("declined", Self.declinedRecentlyMessage(program.name, asked), program, need)
        }
        guard let ask else { return ControlError(code: "unavailable", message: Self.notReadyMessage(program.name, asked)) }
        switch await ask(ControlConsentQuestion(program: program, identity: identity, use: need.use, request: asked)) {
        case .allowed:
            approvals.approve(identity, name: program.name, path: program.path, use: need.use)
            return nil
        case .declined:
            declined.withLock { $0[memory] = .now }
            return Self.refused("declined", Self.declinedMessage(program.name, asked), program, need)
        case .timedOut:
            return Self.refused("timed_out", Self.timedOutMessage(program.name, asked), program, need)
        }
    }

    /// What the person is told was asked for: the action an `action.run` runs, else the method.
    static func asked(_ request: ControlRequest) -> String {
        if request.method == "action.run", let action = (request.params["action"] ?? request.params["id"] ?? request.params["cli_name"])?.stringValue,
           !action.isEmpty {
            return action
        }
        return request.method
    }

    static func refused(_ code: String, _ message: String, _ program: ControlCallerProgram, _ need: ControlSensitiveNeed) -> ControlError {
        ControlError(code: "consent.\(code)", message: message,
                     data: ["program": .string(program.name), "use": .string(need.use.rawValue), "level": .string(need.level.rawValue)])
    }

    static func unsigned(_ program: ControlCallerProgram, asked: String) -> ControlError {
        ControlError(code: "consent.unsigned", message: unsignedMessage(program.name, asked),
                     data: ["program": .string(program.name), "path": .string(program.path)])
    }

    static func unidentified(_ asked: String) -> ControlError {
        ControlError(code: "consent.no_program", message: unidentifiedMessage(asked))
    }

    static func terminalCommand(_ asked: String) -> ControlError {
        ControlError(code: "consent.no_program", message: terminalCommandMessage(asked))
    }
}

extension ControlConsentGate {
    /// The gate a control service starts with: it tells cmux's own code and programs inside cmux from the rest, and
    /// refuses what would need the person's answer until the app installs its own gate.
    public static func starting(server: ControlSocketServer) -> ControlConsentGate {
        let resolver = ControlCallerResolver.system(ownCode: ControlOwnCode.lazy(bundle: .main),
                                                    untrusted: server.configuration.untrustedProcesses)
        return ControlConsentGate(caller: { [weak server] in server?.realCaller($0, resolver: resolver) },
                                  approvals: ControlProgramApprovals(storage: .memory()), holdsNothing: headlessTestLaunch, ask: nil)
    }

    /// Whether this is a DEBUG build a test script launched headless to drive from outside (the frame-pacing and
    /// performance benches: `CMUX_NEXT_SOCKET_MODE=automation` with `CMUX_NEXT_NO_ACTIVATE=1`), where no person is
    /// there to answer a card. A release build never is, whatever its environment or cmux.json says.
    public static var headlessTestLaunch: Bool { headlessTestLaunch(in: ProcessInfo.processInfo.environment) }

    static func headlessTestLaunch(in environment: [String: String]) -> Bool {
        #if DEBUG
        return environment["CMUX_NEXT_SOCKET_MODE"] == "automation" && environment["CMUX_NEXT_NO_ACTIVATE"] == "1"
        #else
        return false
        #endif
    }
}

extension ControlSocketServer {
    /// The real caller on `connection` (``ControlCallerResolver``), checked by the peer's audit token; nil once the
    /// connection closed.
    public func realCaller(_ connection: ControlConnectionID, resolver: ControlCallerResolver) -> ControlRealCaller? {
        guard let pid = peers.pid(connection) else { return nil }
        let token = state.withLock { $0.connections[connection]?.peerAuditToken }
        return resolver.resolve(pid, token: token)
    }
}
