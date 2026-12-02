import CmuxNextDesign
import CmuxNextTestSupport
import Testing

extension Trait where Self == PinnedSwitch {
    /// The suite tests the path with in-tree Chromium pages off (the overlay panel, page child windows and their
    /// divider catchers, the child-window focus grant): each of its tests holds the mode's slot, runs with the mode
    /// off, then gives the mode back unlatched, so the next read takes the process default.
    nonisolated static var inTreePagesOff: Self {
        PinnedSwitch(slot: .inTreePages,
                     pin: { InTreePages.shared.setForTesting(requested: false) },
                     restore: { InTreePages.shared.setForTesting(requested: nil) })
    }

    /// The suite sets the in-tree mode in its own tests' bodies: each test holds the mode's slot for its whole run, so
    /// no suite that pins the mode changes it in the middle, and the mode goes back unlatched after it.
    nonisolated static var inTreePagesHeld: Self {
        PinnedSwitch(slot: .inTreePages, pin: nil,
                     restore: { InTreePages.shared.setForTesting(requested: nil) })
    }
}
