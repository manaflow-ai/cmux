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

/// The app offers Bluetooth alone (owner decision, 2026-12-11): its registry (the plain `IPhoneDriverRegistry()`)
/// drops the XCTest runner and iPhone Mirroring, ignores a run that names one, and plans Bluetooth whatever the old
/// `iphoneUse.driver` setting says. Only a test registry (`allowingUnofferedDrivers`) takes them.
@Suite struct IPhoneDriverOfferTests {
    let phone = PhoneDeviceID(mode: .device, raw: "DEV-1")

    @Test func theAppsRegistryTakesBluetoothAlone() {
        let registry = IPhoneDriverRegistry()
        #expect(!registry.register(FakeIPhoneDriver(.xctest)))
        #expect(registry.register(FakeIPhoneDriver(.bluetooth)))
        #expect(!registry.register(FakeIPhoneDriver(.mirroring)))
        #expect(registry.drivers.all.map(\.kind) == [.bluetooth])
        #expect(IPhoneDriverKind.offered == [.bluetooth])
    }

    @Test func aNamedOrSetDriverStillPlansBluetooth() async throws {
        let registry = IPhoneDriverRegistry()
        let bluetooth = FakeIPhoneDriver(.bluetooth)
        registry.register(bluetooth)
        registry.register(FakeIPhoneDriver(.xctest))
        registry.prefer(.xctest, for: "DEV-1")
        registry.setting = .mirroring
        #expect(registry.preferred("DEV-1") == nil, "a driver cmux does not offer is not kept")
        #expect(registry.plan("DEV-1").order == [.bluetooth])
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), drivers: registry)
        try await backend.send(.tap(PhonePoint(x: 3, y: 4)), to: phone)
        #expect(bluetooth.sent == [.tap(PhonePoint(x: 3, y: 4))])
        await registry.refreshReadiness("DEV-1")
        #expect(registry.lastReadiness("DEV-1").keys.sorted { $0.rawValue < $1.rawValue } == [.bluetooth])
        #expect(registry.activeDriver("DEV-1") == .bluetooth)
    }

    @Test func bluetoothNotSetUpSaysItsStep() async {
        let registry = IPhoneDriverRegistry()
        registry.register(FakeIPhoneDriver(.bluetooth, readiness: .needsSetup("Pair it.")))
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), drivers: registry)
        do {
            try await backend.send(.tap(PhonePoint(x: 1, y: 1)), to: phone)
            Issue.record("no driver is ready")
        } catch {
            #expect("\(error)".contains("bluetooth: Pair it."))
        }
    }
}

/// A real iPhone's input, screen size, tree and screenshot go to the driver the run named, else the first ready one;
/// with none ready a screenshot still comes from devicectl. (The routing the test switch keeps for unoffered drivers.)
@Suite struct IPhoneDriverRoutingTests {
    let phone = PhoneDeviceID(mode: .device, raw: "DEV-1")

    @Test func inputGoesToTheFirstReadyDriverInTheJudgedOrder() async throws {
        let registry = IPhoneDriverRegistry(allowingUnofferedDrivers: true)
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
        let registry = IPhoneDriverRegistry(allowingUnofferedDrivers: true)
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
        let registry = IPhoneDriverRegistry(allowingUnofferedDrivers: true)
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
        let registry = IPhoneDriverRegistry(allowingUnofferedDrivers: true)
        registry.register(FakeIPhoneDriver(.mirroring))
        #expect(!registry.hasReadyDriver("DEV-1"), "nothing read yet")
        await registry.refreshReadiness("DEV-1")
        #expect(registry.hasReadyDriver("DEV-1"))
        registry.unregister(.mirroring)
        #expect(!registry.hasReadyDriver("DEV-1"))
    }
}
