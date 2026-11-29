import AppKit

/// Your Devices rows kept across builds (Leo 2026-11-29: "i seemed to beachball extremely hard on the scren sharing
/// screen like there were so many hosts"). A fleet lists over a hundred hosts and every presence or permission change
/// rebuilds the page: building each row's stacks and constraints again each time is what held the main thread. A row
/// whose ``Key`` did not change is the same view. The theme's colors are not in the key (`paint` inks every view after
/// a build); the borders and the type scale are.
@MainActor
final class MacScreenRowCache {
    /// Everything a device row is drawn from.
    struct Key: Equatable {
        var device: MacScreenHomeSnapshot.Device
        /// nil: a classic row (its state is read from `device`).
        var state: MacScreenHomeView.RowState?
        var look: MacScreenDevicesLook
        var placement: MacScreenSetupPlacement
        var borders: Bool
        var typeSizes: [CGFloat]
    }

    /// The last build's rows, by device and state.
    private var kept: [String: (key: Key, view: NSView)] = [:]
    /// The rows the build under way used; they become ``kept`` at ``endBuild()``.
    private var used: [String: (key: Key, view: NSView)] = [:]

    /// The row of `key` from the last build when its key is the same, else a new one from `make`.
    func row(_ key: Key, make: () -> NSView) -> NSView {
        let id = key.device.id + "\u{0}" + (key.state.map { "\($0)" } ?? "classic")
        if let hit = kept[id], hit.key == key {
            used[id] = hit
            return hit.view
        }
        let view = make()
        used[id] = (key, view)
        return view
    }

    /// The wrapping labels of the last build, which `layoutPage` fits to their width (no walk of every row's views).
    private(set) var wrappingLabels: [MacScreenText] = []

    /// The build ended with `views` under the page: rows it did not use are dropped, its wrapping labels kept.
    func endBuild(labels views: [NSView]) {
        kept = used
        used = [:]
        wrappingLabels = views.compactMap { ($0 as? MacScreenText).flatMap { $0.wraps ? $0 : nil } }
    }

    /// `home`'s row of `device`, kept from the last build while nothing it draws changed (nil `state`: a classic row).
    func row(of device: MacScreenHomeSnapshot.Device, state: MacScreenHomeView.RowState?, look: MacScreenDevicesLook,
             placement: MacScreenSetupPlacement = .standard, in home: MacScreenHomeView) -> NSView {
        let key = Key(device: device, state: state, look: look, placement: placement, borders: home.colors.borders,
                      typeSizes: MacScreenType.sizes)
        return row(key) {
            state.map { home.quietRow(device, state: $0) } ?? home.classicRow(device, placement: placement)
        }
    }
}
