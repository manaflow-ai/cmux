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

    /// Cable and Bluetooth are the drivers the app offers: launch registers them, Cable first, and the app's registry
    /// drops xctest and mirroring even if something registers them. Registering starts no helper.
    @Test func theAppRegistersCableThenBluetooth() {
        let phones = phones()
        let cable = FakeCableHelper()
        IPhoneDriverWiring.register(phones, bluetooth: Self.off, cable: cable)
        #expect(phones.drivers.drivers.all.map(\.kind) == [.cable, .bluetooth])
        IPhoneDriverWiring.registerUnoffered(phones, mirroring: Self.off)
        #expect(phones.drivers.drivers.all.map(\.kind) == [.cable, .bluetooth])
        #expect(cable.requests.isEmpty)
    }

    /// The unoffered drivers stay compiled and still register, in the judged order, on a test registry.
    @Test func aTestRegistryStillTakesTheUnofferedDriversInOrder() {
        let phones = phones(IPhoneDriverRegistry(allowingUnofferedDrivers: true))
        IPhoneDriverWiring.registerUnoffered(phones, mirroring: Self.off)
        IPhoneDriverWiring.register(phones, bluetooth: Self.off, cable: FakeCableHelper())
        #expect(phones.drivers.drivers.all.map(\.kind) == [.cable, .xctest, .bluetooth, .mirroring])
    }

    @Test func mirroringIsForTheOnlyRealPhone() {
        #expect(IPhoneDriverWiring.mirroredPhone(among: []) == nil)
        #expect(IPhoneDriverWiring.mirroredPhone(among: ["A"]) == "A")
        // Several phones: no phone matches, so one phone's taps never go to another.
        #expect(IPhoneDriverWiring.mirroredPhone(among: ["A", "B"]) == "")
    }
}
