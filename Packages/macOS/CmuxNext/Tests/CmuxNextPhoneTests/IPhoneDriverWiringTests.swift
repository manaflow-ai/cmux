import CmuxNextPhone
@testable import CmuxNextPhoneActions
import Foundation
import Testing

/// The real-iPhone drivers the app registers at launch (IPhoneDriverWiring.swift).
@MainActor
@Suite struct IPhoneDriverWiringTests {
    @Test func allThreeDriversRegisterInTheJudgedOrder() {
        let phones = PhoneService(backend: XcodePhoneBackend(), recordings: URL(fileURLWithPath: "/tmp/cmux-wiring-test/recordings"),
                                  scratch: URL(fileURLWithPath: "/tmp/cmux-wiring-test/scratch"))
        let off: IPhoneDriverWiring.HelperCall = { _ in throw BluetoothHostError(code: BluetoothHostError.unavailable, message: "off") }
        IPhoneDriverWiring.register(phones, bluetooth: off, mirroring: off)
        #expect(phones.drivers.drivers.all.map(\.kind) == [.xctest, .bluetooth, .mirroring])
    }

    @Test func mirroringIsForTheOnlyRealPhone() {
        #expect(IPhoneDriverWiring.mirroredPhone(among: []) == nil)
        #expect(IPhoneDriverWiring.mirroredPhone(among: ["A"]) == "A")
        // Several phones: no phone matches, so one phone's taps never go to another.
        #expect(IPhoneDriverWiring.mirroredPhone(among: ["A", "B"]) == "")
    }
}
