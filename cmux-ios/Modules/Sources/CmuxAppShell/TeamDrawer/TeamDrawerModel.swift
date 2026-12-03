import Observation
import UIKit

/// SwiftUI's handle on the team drawer: the page of teams that sits under the tabs and shows when
/// the tabs are pushed aside (docs/team-drawer.md).
///
/// The UIKit container (`TeamDrawerController`) owns the geometry and the animation, and writes
/// `isOpen`. SwiftUI asks for open and close through this model.
@MainActor
@Observable
final class TeamDrawerModel {
    /// The settled state: true while open or on its way open.
    var isOpen = false
    /// Whether a rightward pan may open the drawer: only on a tab's root, never on a pushed page
    /// (there the swipe is the system's Back).
    var allowsInteractiveOpen = true

    @ObservationIgnored weak var controller: TeamDrawerController?

    func open() { controller?.setOpen(true, velocity: 0) }
    func close() { controller?.setOpen(false, velocity: 0) }

    /// Takes a picture of the tabs as they are and fades it out, so a team switch crossfades to
    /// the new team's lists instead of popping.
    func crossfadeContent() { controller?.crossfadeContent() }
}
