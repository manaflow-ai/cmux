public import CmuxNextPhone
public import Foundation

/// Registers the real-iPhone drivers on the app's one registry (``PhoneService/drivers``), once at launch
/// (plans/cmux-next/iphone-use.md). The registry keeps ``IPhoneDriverKind`` order (xctest, bluetooth, mirroring)
/// whatever order they register in. The two drivers that need a system grant (bluetooth: Bluetooth and Camera;
/// mirroring: Screen Recording and Accessibility) reach the Computer Use helper through cmux Remote (the app passes
/// `CmuxRemoteService.iphoneBluetooth` and `.iphoneMirroring`), so the person grants each permission once, to the
/// helper, in the existing Computer Use setup.
@MainActor
public struct IPhoneDriverWiring {
    public init() {}
    public typealias HelperCall = @Sendable (Data) async throws -> Data

    public static func register(_ phones: PhoneService, bluetooth: @escaping HelperCall, mirroring: @escaping HelperCall) {
        let developerDirectory = phones.live?.developerDirectory
        phones.drivers.register(IPhoneDriverKind.xctestDriver(developerDirectory: developerDirectory))
        phones.drivers.register(BluetoothIPhoneDriver(host: BluetoothHostCall(bluetooth),
                                                      runner: PhoneProcessRunner(developerDirectory: developerDirectory)))
        phones.drivers.register(MirroringIPhoneDriver(host: MirroringHostCall(mirroring),
                                                      mirroredPhone: { [weak phones] in await mirroredPhone(phones) },
                                                      knownScreen: { _ in nil }))
    }

    /// The phone iPhone Mirroring shows. The window does not say which phone it is, so with one real iPhone on this
    /// Mac it is that one; with several the driver declines every phone (an empty id matches none) rather than send
    /// one phone's taps to another.
    static func mirroredPhone(_ phones: PhoneService?) -> String? {
        mirroredPhone(among: phones?.devices.filter { $0.mode == .device }.map(\.id.raw) ?? [])
    }

    nonisolated static func mirroredPhone(among real: [String]) -> String? {
        real.count == 1 ? real[0] : real.isEmpty ? nil : ""
    }
}
