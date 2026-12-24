import CmuxNextCompat
import CmuxNextDevices
public import CmuxNextTerminal

/// Notice fields from the daemon's terminal size state, mapped by ``TerminalSharingMap/sizedFor(_:)``.
public nonisolated struct TerminalSharingNotice: Sendable {
    public var ownerName: String?, ownerKind: String?, sameDevice: Bool, cols: Int, rows: Int
    public var fixedSize: Bool, takeOverSetsLatest: Bool
    public init(ownerName: String?, ownerKind: String?, sameDevice: Bool, cols: Int, rows: Int, fixedSize: Bool = false, takeOverSetsLatest: Bool = false) {
        self.ownerName = ownerName; self.ownerKind = ownerKind; self.sameDevice = sameDevice
        self.cols = cols; self.rows = rows; self.fixedSize = fixedSize; self.takeOverSetsLatest = takeOverSetsLatest
    }
}

/// Shared sizing state fields from the daemon, mapped by ``TerminalSharingMap/sharing(_:participant:)``.
public nonisolated struct TerminalSharingState: Sendable {
    public nonisolated struct Participant: Sendable {
        public var id: String, deviceKind: String?, deviceName: String?, displayName: String, deviceID: String?, cols: Int?, rows: Int?
        public init(id: String, deviceKind: String? = nil, deviceName: String? = nil, displayName: String? = nil, deviceID: String? = nil, cols: Int? = nil, rows: Int? = nil) {
            self.id = id; self.deviceKind = deviceKind; self.deviceName = deviceName
            self.displayName = displayName ?? deviceName ?? id; self.deviceID = deviceID; self.cols = cols; self.rows = rows
        }
    }
    public var cols: Int, rows: Int, owners: [String], policyMode: String?, reason: String?, participants: [Participant]
    public init(cols: Int, rows: Int, owners: [String], policyMode: String?, reason: String?, participants: [Participant]) {
        self.cols = cols; self.rows = rows; self.owners = owners; self.policyMode = policyMode; self.reason = reason; self.participants = participants
    }
}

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
    public static func sizedFor(_ notice: TerminalSharingNotice) -> TerminalSizedFor {
        TerminalSizedFor(deviceName: notice.ownerName, deviceKind: notice.ownerKind, sameDevice: notice.sameDevice,
                         grid: TerminalGridSize(columns: notice.cols, rows: notice.rows),
                         fixedSize: notice.fixedSize, takeOverSetsLatest: notice.takeOverSetsLatest,
                         symbol: notice.fixedSize ? TerminalSizedFor.fixedSymbol
                             : notice.sameDevice ? TerminalSizedFor.anotherWindowSymbol : deviceSymbol(notice.ownerKind))
    }

    /// The Connected Devices popover's model from the size state `participant` (this view) reads:
    /// a view on this Mac is one of the same kind and name as this view's (the notice's `sameDevice`).
    public static func sharing(_ state: TerminalSharingState, participant: String?) -> TerminalSizeSharing {
        let mine = state.participants.first { $0.id == participant }
        let devices = state.participants.map { other in
            let isThisView = other.id == participant
            let isThisMac = isThisView || (mine != nil && other.deviceKind == mine?.deviceKind
                && other.deviceName != nil && other.deviceName == mine?.deviceName)
            let viewport: TerminalGridSize? = if let cols = other.cols, let rows = other.rows { TerminalGridSize(columns: cols, rows: rows) } else { nil }
            return TerminalSizeSharing.Device(
                id: other.id, name: other.deviceName ?? other.displayName, kind: other.deviceKind ?? "unknown",
                symbol: isThisMac ? TerminalSizedFor.anotherWindowSymbol : deviceSymbol(other.deviceKind),
                deviceID: other.deviceID, viewport: viewport,
                setsSize: state.owners.contains(other.id), isThisView: isThisView, isThisMac: isThisMac)
        }
        return TerminalSizeSharing(grid: TerminalGridSize(columns: state.cols, rows: state.rows), reason: state.reason,
                                   mode: state.policyMode, devices: devices)
    }

    /// A sizing participant's glyph from the shared device-kind table (cmux-device-kind, `DeviceGlyphKind`):
    /// a phone or tablet draws its own; a kind the table does not name draws the table's generic display.
    public static func deviceSymbol(_ kind: String?) -> String {
        DeviceGlyphKind(name: kind)?.symbol ?? TerminalSizedFor.genericSymbol
    }
}
