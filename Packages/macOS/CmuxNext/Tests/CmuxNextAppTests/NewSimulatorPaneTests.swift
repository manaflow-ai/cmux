import AppKit
import CmuxNextActions
import CmuxNextPhone
import Foundation
import Testing
@testable import CmuxNextApp
@testable import CmuxNextDaemon

/// New Simulator Pane ran `phone.show`, which selects the window's one phone tab: with a phone tab
/// open, nothing new appeared (2026-12-11 feedback: "New simulator pane doesn't open another
/// simulator pane"). It opens a phone tab in a new split right of the focused pane, every time.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct NewSimulatorPaneTests {
    @Test func newSimulatorPaneOpensAPhoneTabInANewSplitEvenWithOneOpen() async throws {
        let fixture = try CloudFileRoutingTests.fixture(localPane: true)
        defer { fixture.close() }
        let services = fixture.services, daemon = fixture.pane.daemon
        let identity = DaemonIdentity(capabilities: ["page-tabs-v1", "page-tab-route-v1", DaemonCapability.conversationTabSplit.rawValue,
                                                     DaemonCapability.splitClientKeys.rawValue], generation: "new-simulator-pane")
        daemon.store.noteHandshake(identity)
        daemon.store.connectionState = .connected(identity)
        let folder = FileManager.default.temporaryDirectory.appending(path: "new-sim-pane-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = PhonePageTab(phones: PhoneService(backend: NoPhones(), recordings: folder.appending(path: "recordings"),
                                                     scratch: folder.appending(path: "scratch")))
        services.pages.register(page)
        var made: [(page: String, split: ConversationTabSplit?)] = []
        services.pages.createStoreTab = { _, _, page, _, _, split in
            made.append((page, split))
            return (PageTabCreated(key: "phone-tab-\(made.count)", surface: SurfaceID(rawValue: UInt64(90 + made.count))), nil)
        }
        // A phone tab is open already (as `phone.show` opens it, in the pane).
        _ = try #require(services.pages.openStoreTab(.phone, in: fixture.pane, window: fixture.controller, focus: false))
        try await PasswordManagerRouteTests.until({ made.count == 1 }, report: { "the first phone tab was not created" })
        #expect(made[0].split == nil)

        PhoneHandlers.bindNewSimulatorPane(into: services.registry, context: AppActionContext(services: services), page: page)
        let target = ActionTargetRef(kind: .pane, id: fixture.pane.paneKey)
        #expect(services.registry.perform("palette.newSimulatorPane", invocation: ActionInvocation(target: target)))

        try await PasswordManagerRouteTests.until({ made.count == 2 }, report: { "New Simulator Pane made no phone tab: it reused the open one" })
        #expect(made[1].page == InternalPageID.phone.rawValue)
        #expect(made[1].split?.direction == .right, "the new phone tab must open in a new split, not in the focused pane")
    }
}

/// A Mac with no phones.
private struct NoPhones: PhoneBackend {
    struct Absent: Error {}
    func devices() async throws -> [PhoneDevice] { [] }
    func capabilities(for device: PhoneDevice) -> PhoneCapabilities { [] }
    func boot(_ id: PhoneDeviceID) async throws { throw Absent() }
    func shutdown(_ id: PhoneDeviceID) async throws { throw Absent() }
    func screenshot(_ id: PhoneDeviceID, to file: URL) async throws { throw Absent() }
    func startVideo(_ id: PhoneDeviceID, to file: URL) async throws -> any PhoneRunningCommand { throw Absent() }
    func startLog(_ id: PhoneDeviceID, to file: URL) async throws -> (any PhoneRunningCommand)? { nil }
    func send(_ input: PhoneInput, to id: PhoneDeviceID) async throws { throw Absent() }
}
