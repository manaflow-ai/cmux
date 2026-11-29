import AppKit

extension MacScreenHomeView {
    // MARK: Row reuse (Leo 2026-11-29: "i seemed to beachball extremely hard on the scren sharing screen like there were so many hosts")

    /// Everything a device row is drawn from: a row whose key did not change is the same view, kept across builds.
    /// The theme's colors are not in it (`paint` inks every view after a build); the borders and the type scale are.
    struct RowKey: Equatable {
        var device: MacScreenHomeSnapshot.Device
        /// nil: a classic row (its state is read from `device`).
        var state: RowState?
        var look: MacScreenDevicesLook
        var placement: MacScreenSetupPlacement
        var borders = true
        var typeSizes: [CGFloat] = []
    }

    /// The row of `key` from the last build when its key is the same, else a new one from `make`. A fleet lists
    /// over a hundred hosts and every presence or permission change rebuilds the page: rebuilding each row's
    /// stacks and constraints each time is what held the main thread.
    func reusedRow(_ key: RowKey, make: () -> NSView) -> NSView {
        var key = key
        key.borders = colors.borders
        key.typeSizes = MacScreenType.sizes
        let id = key.device.id + "\u{0}" + (key.state.map { "\($0)" } ?? "classic")
        if let kept = rowCache[id], kept.key == key {
            rowsUsed[id] = kept
            return kept.view
        }
        let view = make()
        rowsUsed[id] = (key, view)
        return view
    }

    /// A Your Devices row in the quiet looks, kept from the last build while nothing it draws changed.
    func reusedQuietRow(_ device: MacScreenHomeSnapshot.Device, state: RowState, look: MacScreenDevicesLook) -> NSView {
        reusedRow(RowKey(device: device, state: state, look: look, placement: .standard)) { quietRow(device, state: state) }
    }

    /// A classic Your Devices row, kept from the last build while nothing it draws changed.
    func reusedClassicRow(_ device: MacScreenHomeSnapshot.Device, placement: MacScreenSetupPlacement) -> NSView {
        reusedRow(RowKey(device: device, state: nil, look: .classic, placement: placement)) { classicRow(device, placement: placement) }
    }
}
