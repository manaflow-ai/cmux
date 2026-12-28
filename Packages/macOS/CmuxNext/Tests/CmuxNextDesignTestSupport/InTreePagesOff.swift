import CmuxNextDesign
public import CmuxNextTestSupport
public import Testing

extension Trait where Self == PinnedSwitch {
    /// The suite tests the path with in-tree Chromium pages off (the overlay panel, page child windows and their
    /// divider catchers, the child-window focus grant): its tests share the mode's slot with every other pinned test,
    /// run with the mode off, and never beside a test that sets the mode; the last to leave gives the mode back
    /// unlatched, so the next read takes the process default.
    public nonisolated static var inTreePagesOff: Self {
        PinnedSwitch(slot: .inTreePages,
                     pin: { InTreePages.shared.setForTesting(requested: false) },
                     restore: { InTreePages.shared.setForTesting(requested: nil) })
    }

    /// The suite sets the in-tree mode in its own tests' bodies: each test holds the mode's slot alone for its whole
    /// run, so no pinned test runs beside it, and the mode goes back unlatched after it.
    public nonisolated static var inTreePagesHeld: Self {
        PinnedSwitch(slot: .inTreePages, pin: nil,
                     restore: { InTreePages.shared.setForTesting(requested: nil) })
    }
}
