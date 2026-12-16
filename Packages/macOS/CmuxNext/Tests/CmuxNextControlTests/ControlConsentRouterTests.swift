import CmuxNextActions
import CmuxNextCompat
@testable import CmuxNextControl
import CmuxNextDesign
import CmuxNextSettings
import Foundation
import Testing

/// The router holds a sensitive request at its gate before the method runs, and the control service has a gate from
/// its first connection on, whatever cmux.json says: the tier is code, not a setting.
@MainActor
@Suite(.serialized) struct ControlConsentRouterTests {
    nonisolated static let python = ControlCallerProgram(
        pid: 302, name: "python3", path: "/usr/bin/python3",
        signature: ControlCodeSignature(identifier: "com.apple.python3", teamID: nil, isApple: true, cdhash: "aa", path: "/usr/bin/python3"),
        insideCmux: false, isInterpreter: true)

    /// How many times the stand-in method ran.
    final class RunCount: Sendable {
        private let count = Mutex(0)
        var value: Int { count.withLock { $0 } }
        func add() { count.withLock { $0 += 1 } }
    }

    /// A stand-in `auth.token` that counts the times it ran.
    static func tokenMethod(_ ran: RunCount) -> ControlMethod {
        .async("auth.token") { _ in
            ran.add()
            return ["token": "t"]
        }
    }

    @Test func aDeclinedRequestNeverReachesItsMethod() async {
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor())
        let ran = RunCount()
        router.register([Self.tokenMethod(ran)])
        router.installConsentGate(ControlConsentGate(caller: { _ in .program(Self.python) },
                                                     approvals: ControlProgramApprovals(storage: .memory())) { _ in .declined })
        let socket = ControlConnectionID(rawValue: 9)
        let refused = await router.handle(ControlRequest(id: "1", method: "auth.token"), connection: socket)
        #expect(refused.failure?.code == "consent.declined")
        #expect(ran.value == 0)
        // From inside the app the same request runs.
        _ = try? await router.handle(ControlRequest(id: "2", method: "auth.token")).get()
        #expect(ran.value == 1)
        // An ordinary request on the socket is not held.
        #expect((try? await router.handle(ControlRequest(id: "3", method: "system.ping"), connection: socket).get()) != nil)
    }

    @Test func anAllowedRequestRunsAndTheApprovalIsListedAndRevoked() async throws {
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor())
        let ran = RunCount()
        let approvals = ControlProgramApprovals(storage: .memory())
        router.register([Self.tokenMethod(ran)] + approvals.controlMethods())
        router.installConsentGate(ControlConsentGate(caller: { _ in .program(Self.python) }, approvals: approvals) { _ in .allowed })
        let socket = ControlConnectionID(rawValue: 10)
        _ = try await router.handle(ControlRequest(id: "1", method: "auth.token"), connection: socket).get()
        #expect(ran.value == 1)

        let listed = try await router.handle(ControlRequest(id: "2", method: "socket.approvals.list"), connection: socket).get()
        let program = try #require(listed["programs"]?.arrayValue?.first?.objectValue)
        #expect(program["key"] == .string("apple.com.apple.python3"))
        #expect(program["uses"] == .array([.string("accountSignIn")]))
        #expect(program["signer"] == .string("Apple"))

        let bad = await router.handle(ControlRequest(id: "3", method: "socket.approvals.revoke", params: ["key": "apple.com.apple.python3", "use": "everything"]))
        #expect(bad.failure?.code == "invalid_params")
        #expect(await router.handle(ControlRequest(id: "4", method: "socket.approvals.revoke")).failure?.code == "invalid_params")
        let revoked = try await router.handle(ControlRequest(id: "5", method: "socket.approvals.revoke", params: ["key": "apple.com.apple.python3"])).get()
        #expect(revoked["revoked"] == .bool(true))
        #expect(approvals.all.isEmpty)
    }

    /// cmux.json in its most open mode (`automation`) leaves the tier on: no setting reaches the gate, and a request on
    /// a connection cmux cannot trace to a program is refused.
    @Test func cmuxJSONCannotSwitchTheTierOff() async throws {
        let socketPath = temporarySocketPath()
        let configURL = URL(fileURLWithPath: socketPath + ".json")
        defer { try? FileManager.default.removeItem(at: configURL) }
        let json = #"{"automation":{"socketControlMode":"automation"}}"#
        try Data(json.utf8).write(to: configURL, options: .atomic)
        let registry = ActionRegistry(catalog: [])
        let settings = SettingsController(registry: registry, design: DesignSettings(), fileURL: configURL,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        defer { settings.stop() }
        await settings.reload()
        let service = try ControlService.start(registry: registry, settings: settings,
                                               launch: LaunchIdentity(bundleID: nil, tag: nil, socketPath: socketPath),
                                               environment: [:], classicMode: nil)
        defer { service.stop() }
        #expect(service.server.configuration.accessMode == .automation)
        let gate = try #require(service.router.consentGate)
        // Only a DEBUG build a bench launched headless holds nothing, by its launch environment, never by cmux.json.
        #expect(gate.holdsNothing == ControlConsentGate.headlessTestLaunch)
        guard !gate.holdsNothing else { return }
        let ran = RunCount()
        service.router.register([Self.tokenMethod(ran)])
        let unknown = ControlConnectionID(rawValue: 424_242)
        let refused = await service.router.handle(ControlRequest(id: "1", method: "auth.token"), connection: unknown)
        #expect(refused.failure?.code == "consent.no_program")
        #expect(ran.value == 0)
        #expect((try? await service.router.handle(ControlRequest(id: "2", method: "system.ping"), connection: unknown).get()) != nil)
    }

    /// A connection's real caller is read past the CLI with the peer's audit token: the test process itself is the
    /// app here, and its own code passes.
    @Test func theAppsOwnProcessOnTheSocketIsItsOwnCode() async throws {
        let socketPath = temporarySocketPath()
        let service = try ControlService.start(
            registry: ActionRegistry(catalog: []), settingsStore: nil,
            configuration: ControlSocketServer.Configuration(path: socketPath, accessMode: .automation),
            identity: testIdentity())
        defer { service.stop() }
        let ran = RunCount()
        service.router.register([Self.tokenMethod(ran)])
        let client = try LineClient(path: socketPath)
        let reply = try JSONValue.parse(Data(client.send(#"{"id":"1","method":"auth.token","params":{}}"#).utf8))
        #expect(reply["result"]?.objectValue?["token"] == .string("t"), "\(reply)")
        #expect(ran.value == 1)
    }
}
