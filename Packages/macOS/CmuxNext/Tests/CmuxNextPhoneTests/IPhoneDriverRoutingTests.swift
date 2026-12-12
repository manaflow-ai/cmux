import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextPhone

/// Records what a real-phone driver is asked to do.
final class FakeIPhoneDriver: IPhoneDeviceDriver {
    let kind: IPhoneDriverKind
    private let state: Mutex<(readiness: IPhoneDriverReadiness, sent: [PhoneInput], shots: [URL])>
    init(_ kind: IPhoneDriverKind, readiness: IPhoneDriverReadiness = .ready) {
        self.kind = kind
        state = Mutex((readiness, [], []))
    }
    var sent: [PhoneInput] { state.withLock { $0.sent } }
    var shots: [URL] { state.withLock { $0.shots } }
    func readiness(_ udid: String) async -> IPhoneDriverReadiness { state.withLock { $0.readiness } }
    func screenshot(_ udid: String, to file: URL) async throws { state.withLock { $0.shots.append(file) } }
    func screenPoints(_ udid: String) async throws -> PhonePoint { PhonePoint(x: 402, y: 874) }
    func send(_ input: PhoneInput, to udid: String) async throws { state.withLock { $0.sent.append(input) } }
    func accessibilityTree(_ udid: String) async throws -> PhoneElement {
        PhoneElement(role: "Window", frame: PhoneRect(x: 0, y: 0, width: 402, height: 874),
                     children: [PhoneElement(role: "Button", label: "Settings", frame: PhoneRect(x: 10, y: 20, width: 100, height: 40))])
    }
}

/// A real iPhone's input, screen size, tree and screenshot go to the driver the run named, else (setting `auto`) the
/// first ready one; with none ready a screenshot still comes from devicectl.
@Suite struct IPhoneDriverRoutingTests {
    let phone = PhoneDeviceID(mode: .device, raw: "DEV-1")

    /// A registry on `iphoneUse.driver` `auto` (the default is Bluetooth alone).
    static func automatic() -> IPhoneDriverRegistry {
        let registry = IPhoneDriverRegistry()
        registry.setting = .auto
        return registry
    }

    @Test func inputGoesToTheFirstReadyDriverInOrder() async throws {
        let registry = Self.automatic()
        let mirroring = FakeIPhoneDriver(.mirroring)
        let xctest = FakeIPhoneDriver(.xctest, readiness: .needsSetup("Turn on Developer Mode"))
        registry.register(mirroring)
        registry.register(xctest)
        #expect(registry.drivers.all.map(\.kind) == [.xctest, .mirroring], "registration order does not matter")
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), drivers: registry)
        try await backend.send(.tap(PhonePoint(x: 5, y: 6)), to: phone)
        #expect(mirroring.sent == [.tap(PhonePoint(x: 5, y: 6))])
        #expect(xctest.sent.isEmpty)
        #expect(try await backend.screenPoints(phone) == PhonePoint(x: 402, y: 874))
        #expect(try await backend.accessibilityTree(phone).flattened.count == 2)
    }

    @Test func aNamedDriverIsUsedOrRefusedWithItsSetupStep() async throws {
        let registry = Self.automatic()
        let bluetooth = FakeIPhoneDriver(.bluetooth)
        let xctest = FakeIPhoneDriver(.xctest, readiness: .needsSetup("Turn on Developer Mode"))
        registry.register(bluetooth)
        registry.register(xctest)
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), drivers: registry)
        registry.prefer(.bluetooth, for: "DEV-1")
        try await backend.send(.key(.return, modifiers: [], repeat: 1), to: phone)
        #expect(bluetooth.sent == [.key(.return, modifiers: [], repeat: 1)])
        await #expect(throws: PhoneError.driverNotReady(kind: .xctest, why: .needsSetup("Turn on Developer Mode"))) {
            registry.prefer(.xctest, for: "DEV-1")
            try await backend.send(.tap(PhonePoint(x: 1, y: 1)), to: phone)
        }
    }

    @Test func aScreenshotUsesAReadyDriverElseDevicectl() async throws {
        let runner = FakePhoneRunner()
        let registry = Self.automatic()
        let backend = XcodePhoneBackend(runner: runner, drivers: registry)
        let file = URL(fileURLWithPath: "/tmp/iphone-use-shot.png")
        try await backend.screenshot(phone, to: file)
        #expect(runner.runs.first?.prefix(4) == ["devicectl", "device", "capture", "screenshot"])
        let driver = FakeIPhoneDriver(.xctest)
        registry.register(driver)
        await registry.refreshReadiness("DEV-1")
        try await backend.screenshot(phone, to: file)
        #expect(driver.shots == [file])
        #expect(runner.runs.count == 1)
    }

    @Test func withoutDriversARealPhoneRefusesInput() async {
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), drivers: IPhoneDriverRegistry())
        await #expect(throws: PhoneError.self) { try await backend.send(.tap(PhonePoint(x: 1, y: 1)), to: phone) }
    }

    @Test func readinessIsKeptPerPhoneForTheCapabilityCheck() async {
        let registry = Self.automatic()
        registry.register(FakeIPhoneDriver(.mirroring))
        #expect(!registry.hasReadyDriver("DEV-1"), "nothing read yet")
        await registry.refreshReadiness("DEV-1")
        #expect(registry.hasReadyDriver("DEV-1"))
        registry.unregister(.mirroring)
        #expect(!registry.hasReadyDriver("DEV-1"))
    }
}
