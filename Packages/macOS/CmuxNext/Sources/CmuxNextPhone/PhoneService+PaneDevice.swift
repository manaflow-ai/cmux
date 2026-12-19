import Foundation

extension PhoneService {
    /// The phone a new phone pane shows (New Phone Pane, no `device` named): a simulator no open phone tab
    /// shows (`shown`), ready ones first, else the default phone (`cmux-phone-core`'s `pane_device`).
    /// Read from the phones listed now, so the pane opens in the person's turn. Nil when none are
    /// listed yet or the rules do not answer (an older app FFI): the pane's tab picks the default phone.
    public func paneDevice(besides shown: some Sequence<PhoneDeviceID>) -> PhoneDeviceID? {
        guard !devices.isEmpty else { return nil }
        let fields: [String: Any] = ["devices": devices.map { PhoneRules.field(PhoneDeviceReply($0)) },
                                     "shown": shown.map(\.description)]
        return (try? PhoneRules.decode(PhoneDeviceReply.self, "device", "pane_device", fields, what: "the phone for a new pane"))?.device.id
    }
}
