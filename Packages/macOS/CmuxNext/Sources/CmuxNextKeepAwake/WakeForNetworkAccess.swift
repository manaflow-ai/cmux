import Darwin
import Foundation
import IOKit.ps

/// The Mac's "Wake for network access" (System Settings > Battery > Options, or Energy; `pmset womp`),
/// read for the Mobile card's line about sleep. It lets the Mac wake for devices on its own network
/// (shared files, Screen Sharing, through a Bonjour Sleep Proxy); a phone reaching cmux over the
/// internet cannot use it, and nothing in cmux changes it.
public struct WakeForNetworkAccess {
    public init() {}
    /// The setting for the power source in use now; nil when the Mac reports none.
    public static func current() -> Bool? {
        guard let preferences = activePreferences() else { return nil }
        return value(in: preferences, onBattery: PowerSourceMonitor.onBattery())
    }

    /// `preferences` as IOKit's active power management preferences: one dictionary per power source,
    /// each with `Wake On LAN` (`kIOPMWakeOnLANKey`) as 0 or 1.
    static func value(in preferences: [String: Any], onBattery: Bool) -> Bool? {
        let source = onBattery ? kIOPMBatteryPowerKey : kIOPMACPowerKey
        guard let settings = preferences[source] as? [String: Any], let wake = settings["Wake On LAN"] as? NSNumber
        else { return nil }
        return wake.boolValue
    }

    /// `IOPMCopyActivePMPreferences` (IOKit, the call `pmset -g` makes), looked up at run time: it is exported by
    /// IOKit but not in the SDK's public headers, so a Mac without it reads as unknown, never as off.
    private static func activePreferences() -> [String: Any]? {
        typealias Copy = @convention(c) () -> Unmanaged<CFDictionary>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IOPMCopyActivePMPreferences") else { return nil }
        let copy = unsafeBitCast(symbol, to: Copy.self)
        return copy()?.takeRetainedValue() as? [String: Any]
    }
}
