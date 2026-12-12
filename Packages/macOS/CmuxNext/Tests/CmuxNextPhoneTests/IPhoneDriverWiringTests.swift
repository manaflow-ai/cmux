@testable import CmuxNextPhone
@testable import CmuxNextPhoneActions
import Foundation
import Testing

/// The real-iPhone drivers the app registers at launch (IPhoneDriverWiring.swift).
@MainActor
@Suite struct IPhoneDriverWiringTests {
    static let off: IPhoneDriverWiring.HelperCall = { _ in throw BluetoothHostError(code: BluetoothHostError.unavailable, message: "off") }

    func phones(_ drivers: IPhoneDriverRegistry = IPhoneDriverRegistry()) -> PhoneService {
        PhoneService(backend: XcodePhoneBackend(drivers: drivers), recordings: URL(fileURLWithPath: "/tmp/cmux-wiring-test/recordings"),
                     scratch: URL(fileURLWithPath: "/tmp/cmux-wiring-test/scratch"), drivers: drivers)
    }

    /// Bluetooth is the only driver the app offers (owner decision, 2026-12-11): launch registers it alone, and the
    /// app's registry drops xctest and mirroring even if something registers them.
    @Test func theAppRegistersBluetoothAlone() {
        let phones = phones()
        IPhoneDriverWiring.register(phones, bluetooth: Self.off)
        #expect(phones.drivers.drivers.all.map(\.kind) == [.bluetooth])
        IPhoneDriverWiring.registerUnoffered(phones, mirroring: Self.off)
        #expect(phones.drivers.drivers.all.map(\.kind) == [.bluetooth])
    }

    /// The unoffered drivers stay compiled and still register, in the judged order, on a test registry.
    @Test func aTestRegistryStillTakesTheUnofferedDriversInOrder() {
        let phones = phones(IPhoneDriverRegistry(allowingUnofferedDrivers: true))
        IPhoneDriverWiring.registerUnoffered(phones, mirroring: Self.off)
        IPhoneDriverWiring.register(phones, bluetooth: Self.off)
        #expect(phones.drivers.drivers.all.map(\.kind) == [.xctest, .bluetooth, .mirroring])
    }

    @Test func mirroringIsForTheOnlyRealPhone() {
        #expect(IPhoneDriverWiring.mirroredPhone(among: []) == nil)
        #expect(IPhoneDriverWiring.mirroredPhone(among: ["A"]) == "A")
        // Several phones: no phone matches, so one phone's taps never go to another.
        #expect(IPhoneDriverWiring.mirroredPhone(among: ["A", "B"]) == "")
    }
}
