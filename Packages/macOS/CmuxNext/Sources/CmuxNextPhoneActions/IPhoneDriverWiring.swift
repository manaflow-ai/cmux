public import CmuxNextPhone
public import Foundation

/// Registers the real-iPhone drivers on the app's one registry (``PhoneService/drivers``), once at launch
/// (plans/cmux-next/iphone-use.md). The app offers Cable and Bluetooth (``IPhoneDriverKind/offered``). Cable
/// (``CableIPhoneDriver``) needs no system grant: it reaches the bundled `cmux-iphone-cable` helper directly
/// (``PhoneService/cableHelper``), which loads Xcode's CoreDevice out of the app's process. Bluetooth needs the
/// Bluetooth grant, which the Computer Use helper holds, so it reaches the helper
/// through cmux Remote (the app passes `CmuxRemoteService.iphoneBluetooth`) and the person grants it once, to the
/// helper. The helper's Camera grant gives the phone's live screen (``IPhoneLiveCapture``), which the Cable driver and
/// the phone pane share; macOS asks for it at an agent's first iPhone Use action, or the person's Allow Camera in
/// Settings › iPhone Use (`phone.allowCamera`).
///
/// The XCTest runner and iPhone Mirroring drivers stay compiled for the judge and tests (``registerUnoffered``), but
/// the app never registers them, and the app's registry drops them if anything tries.
@MainActor
public struct IPhoneDriverWiring {
    public init() {}
    public typealias HelperCall = @Sendable (Data) async throws -> Data

    public static func register(_ phones: PhoneService, bluetooth: @escaping HelperCall,
                                cable: (any CableHelping)? = nil) {
        let runner = PhoneProcessRunner(developerDirectory: phones.live?.developerDirectory)
        let host = BluetoothHostCall(bluetooth)
        // The phone's live screen (only the cable is needed): the Cable driver's stills and the phone pane's video.
        let capture = IPhoneLiveCapture(host: host)
        phones.liveCapture = capture
        phones.drivers.register(CableIPhoneDriver(helper: cable ?? phones.cableHelper, runner: runner, capture: capture))
        phones.drivers.register(BluetoothIPhoneDriver(host: host, runner: runner))
    }

    /// The drivers cmux does not offer (xctest, mirroring), for a test registry made with the test switch on
    /// (`IPhoneDriverRegistry(allowingUnofferedDrivers: true)`); the app's registry drops them.
    static func registerUnoffered(_ phones: PhoneService, mirroring: @escaping HelperCall) {
        phones.drivers.register(IPhoneDriverKind.xctestDriver(developerDirectory: phones.live?.developerDirectory))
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
