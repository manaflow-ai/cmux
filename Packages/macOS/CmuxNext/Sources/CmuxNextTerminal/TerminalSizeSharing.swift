public import Foundation
import CmuxNextDesign

/// Who shows one terminal and how its shared grid is sized: what the Connected Devices popover
/// shows, opened from the dimensions chip or the tab's Connected Devices… (Aziz, 2026-12-04:
/// "clicking it should also provide the same configuration abilities as clicking Tab > Connected
/// Devices on iOS"). The Mac twin of the iPhone's sheet (cmux-next-ios `TerminalSizingPresentation`),
/// built by the App from the daemon's size state for this view.
public nonisolated struct TerminalSizeSharing: Sendable, Equatable {
    /// One view of the terminal (a size-state participant).
    public struct Device: Sendable, Equatable, Identifiable {
        public var id: String
        /// The device's name (or its user's name); nil names it by `kind`.
        public var name: String?
        /// `mac`, `iphone`, `ipad`, `tui`, `browser`, `linux`, `windows` or `unknown`.
        public var kind: String
        /// The SF Symbol the App picked for the device (from the shared device-kind table).
        public var symbol: String
        /// The device's stable id, for its `device:<id>` token in the priority order.
        public var deviceID: String?
        /// The grid the view asks for; nil while it shows no size (hidden, released).
        public var viewport: TerminalGridSize?
        /// The view sets the grid (alone, or one dimension of it under Fit the Smallest Viewer).
        public var setsSize: Bool
        /// This very view (this pane in this window).
        public var isThisView: Bool
        /// A view on this Mac: this one or another window's.
        public var isThisMac: Bool

        public init(id: String, name: String?, kind: String, symbol: String, deviceID: String? = nil,
                    viewport: TerminalGridSize?, setsSize: Bool, isThisView: Bool, isThisMac: Bool) {
            self.id = id
            self.name = name
            self.kind = kind
            self.symbol = symbol
            self.deviceID = deviceID
            self.viewport = viewport
            self.setsSize = setsSize
            self.isThisView = isThisView
            self.isThisMac = isThisMac
        }
    }

    /// The terminal's grid now.
    public var grid: TerminalGridSize
    /// Why it has that size: `latest`, `smallest`, `largest`, `priority`, `priority-fallback`,
    /// `fixed` or `held`.
    public var reason: String?
    /// The terminal's own policy mode (this Mac's setting, or Take over's `latest`).
    public var mode: String?
    /// Every view of the terminal, in attach order.
    public var devices: [Device]

    public init(grid: TerminalGridSize, reason: String?, mode: String?, devices: [Device]) {
        self.grid = grid
        self.reason = reason
        self.mode = mode
        self.devices = devices
    }

    /// Another view shows the terminal: another device, or another window of this Mac. The tab's
    /// Connected Devices… shows only then.
    public var isSharedElsewhere: Bool { devices.contains { !$0.isThisView } }

    /// Another view sets the grid, so Take over has something to take.
    public var anotherViewSetsSize: Bool { devices.contains { !$0.isThisView && $0.setsSize } }

    /// Take over sets the terminal to last active first: its policy picks by size or by rank, so a
    /// claim alone would not move the grid (the daemon notice's rule, ``TerminalSizedFor/takeOverSetsLatest``).
    public var takeOverSetsLatest: Bool {
        guard let mode, mode != "latest" else { return false }
        return !(mode == "priority" && reason == "priority-fallback")
    }
}

// MARK: Text

extension TerminalSizeSharing {
    /// `120 × 40`.
    var gridTitle: String { "\(grid.columns) × \(grid.rows)" }

    /// A row's name: This Mac, This Mac's other window, the device's own name, else its kind.
    func title(of device: Device, strings: ModuleResourceBundle = .terminal) -> String {
        if device.isThisView { return strings.text("terminal.devices.thisMac", defaultValue: "This Mac") }
        if device.isThisMac {
            return strings.text("terminal.devices.thisMacOtherWindow", defaultValue: "This Mac, another window")
        }
        if let name = device.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        // Product names are not translated.
        switch device.kind {
        case "iphone": return "iPhone"
        case "ipad": return "iPad"
        case "mac": return "Mac"
        default: return strings.text("terminal.devices.anotherDevice", defaultValue: "Another device")
        }
    }

    /// A row's size: `54×44`, or "Not showing it" while the view asks for none.
    func detail(of device: Device, strings: ModuleResourceBundle = .terminal) -> String {
        guard let viewport = device.viewport else {
            return strings.text("terminal.devices.notShowing", defaultValue: "Not showing it")
        }
        return "\(viewport.columns)×\(viewport.rows)"
    }

    /// Why the grid has its size, naming who sets it: "Fits the smallest viewer: Maya's iPhone".
    func reasonText(strings: ModuleResourceBundle = .terminal) -> String {
        let owners = devices.filter(\.setsSize).map { title(of: $0, strings: strings) }
        let named = owners.isEmpty ? nil : ListFormatter.localizedString(byJoining: owners)
        switch reason {
        case "smallest":
            guard let named else { return strings.text("terminal.devices.reason.smallest", defaultValue: "Fits the smallest viewer") }
            return strings.text("terminal.devices.reason.smallestNamed", defaultValue: "Fits the smallest viewer: \(named)")
        case "largest":
            guard let named else { return strings.text("terminal.devices.reason.largest", defaultValue: "Fits the largest viewer") }
            return strings.text("terminal.devices.reason.largestNamed", defaultValue: "Fits the largest viewer: \(named)")
        case "fixed":
            return strings.text("terminal.devices.reason.fixed", defaultValue: "Fixed size")
        case "held":
            return strings.text("terminal.devices.reason.held", defaultValue: "Kept from the last viewer")
        case "priority":
            guard let named else { return strings.text("terminal.devices.reason.priority", defaultValue: "Set by the first device in order") }
            return strings.text("terminal.devices.reason.priorityNamed", defaultValue: "Set by \(named), first in order")
        default:
            guard let named else { return strings.text("terminal.devices.reason.latest", defaultValue: "Set by the device active last") }
            return strings.text("terminal.devices.reason.latestNamed", defaultValue: "Set by \(named)")
        }
    }
}

// MARK: Priority order

extension TerminalSizeSharing {
    /// This Mac's own views in `mobile.terminalSizingOrder`.
    static let macToken = "mac"
    /// The daemon's cap on the order (`host_policy::MAX_ORDER`).
    static let maxOrder = 32

    /// `mac` or `device:<id>`, with an id of 1 to 128 characters of `[A-Za-z0-9_.:-]` (the daemon's
    /// `valid_token`).
    static func isValidToken(_ token: String) -> Bool {
        if token == macToken { return true }
        guard token.hasPrefix("device:") else { return false }
        let id = token.dropFirst("device:".count)
        return (1...128).contains(id.count)
            && id.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || "_.:-".unicodeScalars.contains($0) }
    }

    /// A device's token: `mac` for a view on this Mac, `device:<id>` for another with an id.
    static func token(of device: Device) -> String? {
        if device.isThisMac || device.isThisView { return macToken }
        return device.deviceID.map { "device:\($0)" }
    }

    /// The priority list to show: the stored order first, then this Mac, then every device in sight
    /// it does not rank, so a reorder ranks every device showing the terminal (the iPhone's
    /// `orderRows`). A stored token of an absent device keeps its slot.
    func orderTokens(_ stored: [String]) -> [String] {
        var tokens: [String] = []
        func add(_ token: String?) {
            guard let token, tokens.count < Self.maxOrder, Self.isValidToken(token), !tokens.contains(token) else { return }
            tokens.append(token)
        }
        let room = stored.contains(Self.macToken) ? Self.maxOrder : Self.maxOrder - 1
        for token in stored.filter(Self.isValidToken).prefix(room) { add(token) }
        add(Self.macToken)
        for device in devices { add(Self.token(of: device)) }
        return tokens
    }

    /// A token's row: its name and symbol, from the device that shows the terminal now.
    func orderRow(_ token: String, strings: ModuleResourceBundle = .terminal) -> (title: String, symbol: String?) {
        if token == Self.macToken { return (strings.text("terminal.devices.thisMac", defaultValue: "This Mac"), devices.first { $0.isThisView }?.symbol) }
        let id = token.hasPrefix("device:") ? String(token.dropFirst("device:".count)) : nil
        if let device = devices.first(where: { !$0.isThisMac && !$0.isThisView && $0.deviceID != nil && $0.deviceID == id }) {
            return (title(of: device, strings: strings), device.symbol)
        }
        return (strings.text("terminal.devices.anotherDevice", defaultValue: "Another device"), nil)
    }

    /// `tokens` with the row at `index` moved by `offset` (-1 up, +1 down); unchanged at an end.
    static func moved(_ tokens: [String], at index: Int, by offset: Int) -> [String] {
        let target = index + offset
        guard tokens.indices.contains(index), tokens.indices.contains(target) else { return tokens }
        var tokens = tokens
        tokens.swapAt(index, target)
        return tokens
    }
}
