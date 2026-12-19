import Foundation

/// iPhone Use's two connections on the phone service: Cable's checks are read with the Bluetooth status
/// (``refreshBluetoothStatus(force:)``), and the connection is decided when asked, from those checks and the setting
/// as it is now, so a changed setting shows at once without reading the phone again.
extension PhoneService {
    /// The drivers follow the connection setting as it is at each input (``IPhoneDriverRegistry/routed(_:)``): Cable or
    /// Bluetooth when the person chose one, else the first ready driver.
    func routeDriversByConnection() {
        drivers.setConnection { [weak self] in
            guard let self else { return .default }
            return await MainActor.run { self.connectionPreference() }
        }
    }

    /// Whether this app has the Cable driver (a registered driver named ``IPhoneConnectionKind/cableDriverName``).
    public var hasCableDriver: Bool {
        drivers.drivers.all.contains { $0.kind.rawValue == IPhoneConnectionKind.cableDriverName }
    }

    /// Whether phone `udid` can use Cable now: a registered Cable driver that answered ready for it when last asked.
    /// Registered alone is not enough: Automatic stays on Bluetooth while the driver itself needs setup.
    public func cableDriverReady(_ udid: String?) -> Bool {
        guard let udid, hasCableDriver else { return false }
        let readiness = Dictionary(drivers.lastReadiness(udid).map { ($0.key.rawValue, $0.value) }) { $1 }
        return IPhoneConnectionKind.cableDriverReady(readiness)
    }

    /// The status phone's connection and why (nil before Cable's checks are read, or with rules that don't answer).
    public var connectionStatus: IPhoneConnectionStatus? {
        let ready = cableDriverReady(Self.statusPhone(devices)?.id.raw)
        return cableFacts.flatMap { IPhoneConnectionRules.status($0, preference: connectionPreference(), cableDriver: ready) }
    }

    /// `device`'s connection, its Cable checks read now (`phone.status`). Nil for a phone that isn't a real iPhone,
    /// without a Cable reader, or with rules that don't answer.
    public func connectionStatus(for device: PhoneDevice, trusted: Bool?, developerMode: Bool?) async -> IPhoneConnectionStatus? {
        guard device.mode == .device,
              let facts = await readCableFacts(device, trusted: trusted, developerMode: developerMode) else { return nil }
        return IPhoneConnectionRules.status(facts, preference: connectionPreference(), cableDriver: cableDriverReady(device.id.raw))
    }

    /// Cable's checks for `phone` (nil: no real iPhone, checked as such), or nil without a reader.
    func readCableFacts(_ phone: PhoneDevice?, trusted: Bool?, developerMode: Bool?) async -> IPhoneCableFacts? {
        guard let cableReader else { return nil }
        let readings = await cableReader.read(udid: phone?.id.raw, trusted: trusted, developerMode: developerMode)
        return IPhoneConnectionRules.facts(readings)
    }
}
