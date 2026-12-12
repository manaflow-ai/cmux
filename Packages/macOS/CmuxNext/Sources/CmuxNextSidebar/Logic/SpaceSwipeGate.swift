/// Which events of a trackpad gesture page the spaces, over the list (`SidebarScrollView`) and over the dots
/// (`ProfileBarView`). Once a gesture pages, every event pages to its end: the tracker reads the gesture's sum so
/// far, and a pull out and back brings that sum near zero, so it stops reading horizontal and the pages froze
/// mid-swipe (Lucas 2026-12-05: "it keeps getting stuck").
nonisolated struct SpaceSwipeGate: Sendable {
    /// A gesture is paging the spaces.
    private(set) var paging = false

    /// The phase to page with for one event of `phase`, or nil when the event does not page. `horizontal`: the
    /// gesture may start paging now.
    mutating func feed(_ phase: ProfileSwipeTracker.Phase, horizontal: Bool) -> ProfileSwipeTracker.Phase? {
        switch phase {
        case .ended, .momentum:
            defer { paging = false }
            // A momentum event while paging means the gesture's end event was lost: end the page there.
            return paging ? .ended : nil
        case .began, .changed:
            if phase == .began { paging = false }
            guard paging || horizontal else { return nil }
            defer { paging = true }
            return paging ? .changed : .began
        }
    }
}
