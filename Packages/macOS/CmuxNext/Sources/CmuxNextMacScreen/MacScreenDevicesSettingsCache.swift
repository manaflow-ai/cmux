import CmuxNextDevices
import Foundation

/// Main-actor cache for localized Rust FFI decodes (`rd_devices_*`) used when building
/// ``MacScreenDevicesSettings/state``. Prevents repeated `JSONSerialization` + `JSONDecoder`
/// storms on large device fleets during post-restart DeviceHub reconnects and repeated
/// `@Observable` reads.
@MainActor
struct MacScreenDevicesSettingsCache {
    struct DeviceRowKey: Hashable {
        var bundlePath: String
        var platform: String?
        var online: Bool
        var isMe: Bool
        var name: String
        var seen: String?
    }

    struct CachedDeviceRow {
        var platform: String
        var presence: String
        var screenAction: MacScreenDevicesSettings.State.ScreenAction?
        var removeConfirm: MacScreenDevicesSettings.State.Confirm
    }

    typealias DevicePass = [DeviceRowKey: CachedDeviceRow]

    private var cachedDeviceRows: DevicePass = [:]
    private var cachedModeTexts: (bundlePath: String, values: [String: String])?
    private var cachedHistory: (
        bundlePath: String,
        localeId: String,
        timeZoneId: String,
        entries: [AuditEntry],
        names: [String: String],
        rows: [MacScreenDevicesSettings.State.HistoryRow]
    )?

    /// Test/diagnostics counters for actual Rust FFI decodes (`rd_devices_*`).
    private(set) var deviceRowFFIDecodes = 0
    private(set) var historyFFIDecodes = 0
    private(set) var modeTextFFIDecodes = 0
    var cachedDeviceRowCount: Int { cachedDeviceRows.count }

    func beginDevicePass(capacity: Int) -> DevicePass {
        var next: DevicePass = [:]
        next.reserveCapacity(capacity)
        return next
    }

    mutating func finishDevicePass(_ next: DevicePass) {
        cachedDeviceRows = next
    }

    mutating func deviceRow(
        for device: HubDevice,
        isMe: Bool,
        bundlePath: String,
        retainingIn nextCache: inout DevicePass
    ) -> CachedDeviceRow {
        let seen = !isMe && !device.online ? device.lastSeenAt?.formatted(.relative(presentation: .named)) : nil
        let key = DeviceRowKey(
            bundlePath: bundlePath,
            platform: device.platform?.rawValue,
            online: device.online,
            isMe: isMe,
            name: device.name,
            seen: seen
        )
        let resolved: CachedDeviceRow
        if let hit = cachedDeviceRows[key] ?? nextCache[key] {
            resolved = hit
        } else {
            deviceRowFFIDecodes += 1
            let row = MacScreenRules.rdDevices("rd_devices_device_row", [
                "platform": device.platform?.rawValue as Any,
                "online": device.online,
                "this_device": isMe,
                "name": device.name,
                "seen": seen as Any,
            ], as: MacScreenDevicesSettings.Wire.Device.self)
            let confirm = row?.remove ?? [:]
            resolved = CachedDeviceRow(
                platform: row?.platform.string ?? "",
                presence: row?.presence.string ?? "",
                screenAction: row?.screen.map { .init(kind: $0.kind, title: $0.title.string, disabled: $0.disabled) },
                removeConfirm: .init(
                    title: confirm["title"]?.string ?? "",
                    body: confirm["body"]?.string ?? "",
                    confirm: confirm["confirm"]?.string ?? ""
                )
            )
        }
        nextCache[key] = resolved
        return resolved
    }

    mutating func modeText(_ mode: RelayAuthMode, bundlePath: String) -> String {
        var values = cachedModeTexts?.bundlePath == bundlePath ? (cachedModeTexts?.values ?? [:]) : [:]
        if let hit = values[mode.rawValue] { return hit }
        modeTextFFIDecodes += 1
        let text = MacScreenDevicesSettings.modeText(mode)
        values[mode.rawValue] = text
        cachedModeTexts = (bundlePath, values)
        return text
    }

    mutating func historyRows(
        _ entries: [AuditEntry],
        names: [String: String],
        bundlePath: String
    ) -> [MacScreenDevicesSettings.State.HistoryRow] {
        let localeId = Locale.current.identifier
        let timeZoneId = TimeZone.current.identifier
        if let hit = cachedHistory,
           hit.bundlePath == bundlePath,
           hit.localeId == localeId,
           hit.timeZoneId == timeZoneId,
           hit.entries == entries,
           hit.names == names {
            return hit.rows
        }
        historyFFIDecodes += 1
        let rows = MacScreenDevicesSettings.historyRows(entries, names: names)
        cachedHistory = (bundlePath, localeId, timeZoneId, entries, names, rows)
        return rows
    }
}
