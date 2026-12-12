public import CmuxNextDaemon
import CmuxNextCompat
import CmuxNextDevices
public import CmuxNextTerminal

/// The daemon's shared sizing (`size-state`) as a terminal view shows it: the dimensions chip's
/// notice and the Connected Devices popover's model. Feature UI never imports the daemon; this
/// module maps its state for the terminal view (plans/cmux-next/sync-ux/DESIGN.md 2.6).
public nonisolated struct TerminalSharingMap {
    public nonisolated init() {}
    /// This Mac in the terminal's shared sizing: views name it, and their attach joins
    /// `shared-sizing-v1` (size states for the chip, and the Mac's name on other devices).
    /// Read once, off the main actor (MacName).
    public static let sizingDevice = Task { TerminalSizingDevice(kind: "mac", name: await MacName().computerName()) }

    /// The chip's notice: who sets the grid, its cols×rows, and the glyph the chip leads with.
    public static func sizedFor(_ notice: TerminalSizeNotice) -> TerminalSizedFor {
        TerminalSizedFor(deviceName: notice.ownerName, deviceKind: notice.ownerKind, sameDevice: notice.sameDevice,
                         grid: TerminalGridSize(columns: notice.cols, rows: notice.rows),
                         fixedSize: notice.fixedSize, takeOverSetsLatest: notice.takeOverSetsLatest,
                         symbol: notice.fixedSize ? TerminalSizedFor.fixedSymbol
                             : notice.sameDevice ? TerminalSizedFor.anotherWindowSymbol : deviceSymbol(notice.ownerKind))
    }

    /// The Connected Devices popover's model from the size state `participant` (this view) reads:
    /// a view on this Mac is one of the same kind and name as this view's (the notice's `sameDevice`).
    public static func sharing(_ state: TerminalSizeState, participant: String?) -> TerminalSizeSharing {
        let mine = state.participants.first { $0.id == participant }
        let devices = state.participants.map { other in
            let isThisView = other.id == participant
            let isThisMac = isThisView || (mine != nil && other.deviceKind == mine?.deviceKind
                && other.deviceName != nil && other.deviceName == mine?.deviceName)
            return TerminalSizeSharing.Device(
                id: other.id, name: other.deviceName ?? other.displayName, kind: other.deviceKind ?? "unknown",
                symbol: isThisMac ? TerminalSizedFor.anotherWindowSymbol : deviceSymbol(other.deviceKind),
                deviceID: other.deviceID,
                viewport: other.viewport.map { TerminalGridSize(columns: $0.cols, rows: $0.rows) },
                setsSize: state.owners.contains(other.id), isThisView: isThisView, isThisMac: isThisMac)
        }
        return TerminalSizeSharing(grid: TerminalGridSize(columns: state.cols, rows: state.rows), reason: state.reason,
                                   mode: state.policy?.mode, devices: devices)
    }

    /// A sizing participant's glyph from the shared device-kind table (cmux-device-kind, `DeviceGlyphKind`):
    /// a phone or tablet draws its own; a kind the table does not name draws the table's generic display.
    public static func deviceSymbol(_ kind: String?) -> String {
        DeviceGlyphKind(name: kind)?.symbol ?? TerminalSizedFor.genericSymbol
    }
}
