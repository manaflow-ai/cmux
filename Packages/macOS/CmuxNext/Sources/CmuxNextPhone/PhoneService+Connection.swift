import Foundation

/// iPhone Use's two connections on the phone service: Cable's checks are read with the Bluetooth status
/// (``refreshBluetoothStatus(force:)``), and the connection is decided when asked, from those checks and the setting
/// as it is now, so a changed setting shows at once without reading the phone again.
extension PhoneService {
    /// Whether this app has the Cable driver (a registered driver named ``IPhoneConnectionKind/cableDriverName``).
    public var hasCableDriver: Bool {
        drivers.drivers.all.contains { $0.kind.rawValue == IPhoneConnectionKind.cableDriverName }
    }

    /// The status phone's connection and why (nil before Cable's checks are read, or with rules that don't answer).
    public var connectionStatus: IPhoneConnectionStatus? {
        cableFacts.flatMap { IPhoneConnectionRules.status($0, preference: connectionPreference(), cableDriver: hasCableDriver) }
    }

    /// `device`'s connection, its Cable checks read now (`phone.status`). Nil for a phone that isn't a real iPhone,
    /// without a Cable reader, or with rules that don't answer.
    public func connectionStatus(for device: PhoneDevice, trusted: Bool?, developerMode: Bool?) async -> IPhoneConnectionStatus? {
        guard device.mode == .device,
              let facts = await readCableFacts(device, trusted: trusted, developerMode: developerMode) else { return nil }
        return IPhoneConnectionRules.status(facts, preference: connectionPreference(), cableDriver: hasCableDriver)
    }

    /// Cable's checks for `phone` (nil: no real iPhone, checked as such), or nil without a reader.
    func readCableFacts(_ phone: PhoneDevice?, trusted: Bool?, developerMode: Bool?) async -> IPhoneCableFacts? {
        guard let cableReader else { return nil }
        let readings = await cableReader.read(udid: phone?.id.raw, trusted: trusted, developerMode: developerMode)
        return IPhoneConnectionRules.facts(readings)
    }
}
