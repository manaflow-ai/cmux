import AppKit
import CmuxNextDesign

/// Your Devices as values over a windowed list (``MacScreenDeviceRows``): the rows a device list makes, and
/// the view of one row when it comes near the viewport.
extension MacScreenHomeView {
    /// Your Devices over a windowed list (``MacScreenDeviceRows``): the page updates its rows as values,
    /// and only the rows near the viewport are views.
    func yourDevicesList() -> NSView {
        let rows = MacScreenDeviceRows(make: { [weak self] row in self?.rowView(row) ?? NSView() },
                                       separator: { MacScreenFill(\.separator) },
                                       paint: { [weak self] view in self?.paint(view) })
        rows.onHeightChange = { [weak self] in self?.needsLayout = true }
        deviceRows = rows
        return MacScreenHomeParts.section(L.t("macScreen.home.yourDevices", "Your Devices"), content: rows)
    }

    /// The view of one row.
    func rowView(_ row: MacScreenDeviceRow) -> NSView {
        switch row {
        case let .quiet(device, state): quietRow(device, state: state)
        case let .classic(device): classicRow(device, placement: devicePlacement)
        case let .offlineGroup(count, _): offlineGroupRow(count: count)
        case let .offlineCount(count): offlineCountRow(count)
        }
    }

    /// The rows of `list` in `look`, as values: one pass over the devices, no views.
    func deviceRowValues(_ list: [MacScreenHomeSnapshot.Device], look: MacScreenDevicesLook) -> [MacScreenDeviceRow] {
        look == .classic ? list.map(MacScreenDeviceRow.classic) : quietRows(list, look: look)
    }

    /// Viewable Macs first, then online ones that are not, then offline ones (folded, listed or counted by `look`).
    func quietRows(_ list: [MacScreenHomeSnapshot.Device], look: MacScreenDevicesLook) -> [MacScreenDeviceRow] {
        var groups: [RowState: [MacScreenDeviceRow]] = [:]
        for device in list {
            let state = Self.rowState(device)
            groups[state, default: []].append(.quiet(device, state))
        }
        var rows = [RowState.usable, .sharingOff, .blocked, .notViewable].flatMap { groups[$0] ?? [] }
        let offline = groups[.offline] ?? []
        guard !offline.isEmpty else { return rows }
        switch look {
        case .quiet:
            rows.append(.offlineGroup(count: offline.count, expanded: offlineExpanded))
            if offlineExpanded { rows += offline }
        case .offlineLines, .classic:
            rows += offline
        case .onlineOnly:
            rows.append(.offlineCount(offline.count))
        }
        return rows
    }
}
