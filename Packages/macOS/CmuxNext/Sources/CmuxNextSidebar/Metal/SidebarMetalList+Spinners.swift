import AppKit

// A row whose template turns a spinner (an agent at work) is drawn by its own view, as the stuck header is: Core
// Animation turns the spinner in the render server, as for today's rows, and the Metal list draws only the row's group
// line slices. Drawn by the Metal list, a spinner on screen kept its frame loop running on the main thread every
// display tick (n5000 stream on cmux19: 1,258 Metal frames of 1,258 ticks, main thread p50 old 0.29 ms, Metal 0.86;
// CPU p95 old 4.2, Metal 4.7).
extension SidebarMetalList {
    /// The spinning rows within the rows the list would realize: they keep their views (`keptKeys`); one past them gives
    /// its view up as a realized row does, and takes one again when it scrolls near.
    func spinningInReach(_ list: SidebarListView) -> [SidebarRowKey] {
        guard !spinning.isEmpty, let clip = list.enclosingScrollView?.contentView.bounds else { return [] }
        let reach = clip.insetBy(dx: 0, dy: -SidebarStyle.overscan)
        return spinning.filter { key in
            list.displayed.row(for: key).map { list.frame(for: $0).intersects(reach) } ?? false
        }
    }

    /// Whether `view` (laid out and displayed, `settle`) turns a spinner.
    static func spins(_ view: NSView) -> Bool {
        view.layer.map { SidebarMetalLayerCompiler.turningLayer(in: $0) != nil } ?? false
    }

    /// `key`'s template spins or not now: a row that starts gets its view at the next flush (`realizeKept`); one that
    /// stops hides its view at once, in the turn the Metal list draws it, so it never shows twice.
    func noteSpinning(_ key: SidebarRowKey, _ spins: Bool) {
        guard spins != spinning.contains(key) else { return }
        counters.spinnerChanges += 1
        spinningChanged = true
        if spins {
            spinning.insert(key)
        } else {
            spinning.remove(key)
            if let list, let view = list.rowViews[key], !keeps(key), !leavesSlot(key, in: list) {
                view.layer?.isHidden = true
            }
        }
        schedule()
    }
}
