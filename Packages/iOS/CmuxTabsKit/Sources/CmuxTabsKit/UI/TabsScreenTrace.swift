#if os(iOS) && DEBUG
/// Diagnosis only: each tab screen's appear and disappear, in order, keyed by its zoom driver,
/// and which of the driver's callbacks are still set. A screen that outlives its window reads
/// here as the events it got and the closures that still hold it.
@MainActor
enum TabsScreenTrace {
    final class Entry {
        weak var driver: TabZoomDriver?
        var events: [String] = []
        init(_ driver: TabZoomDriver) { self.driver = driver }
    }

    private static var entries: [Entry] = []

    static func note(_ driver: TabZoomDriver, _ event: String) {
        entries.removeAll { $0.driver == nil }
        let entry = entries.first { $0.driver === driver } ?? {
            let made = Entry(driver)
            entries.append(made)
            return made
        }()
        entry.events.append(event)
    }

    /// The screens whose driver is still alive: their events and the callbacks still set.
    static func alive() -> [String] {
        entries.compactMap { entry in
            guard let d = entry.driver else { return nil }
            let set = [d.onSettle != nil ? "settle" : nil, d.onHeadingToPage != nil ? "heading" : nil,
                       d.onTurnedBackToOverview != nil ? "turned" : nil, d.onReducedMotionCut != nil ? "cut" : nil]
                .compactMap { $0 }
            return "\(entry.events.joined(separator: ">")) cb=\(set.isEmpty ? "none" : set.joined(separator: "+"))"
        }
    }
}
#endif
