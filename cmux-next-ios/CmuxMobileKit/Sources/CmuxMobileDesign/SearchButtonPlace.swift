#if os(iOS)
import Observation
import SwiftUI

/// Where the tab bar's Search button is on screen, in its window's coordinates: the shell's tab bar
/// reports it, and the Workspaces compose button takes its size and lines up with it. The system
/// draws that button, 62 pt under a phone's list and 48 pt on a rail beside it (a folded phone, an
/// unfolded one in landscape), so it is read from the bar, never assumed.
@MainActor @Observable public final class SearchButtonPlace {
    /// Nil until the bar is laid out, or where Search is not a circle of its own.
    public private(set) var frame: CGRect?

    public init() {}

    /// Takes the button's frame from the bar. One that is no circle (Search drawn inline, as one more
    /// tab) or no button's size is not a button to match.
    public func report(_ frame: CGRect?) {
        let circle = frame.flatMap { frame in
            abs(frame.width - frame.height) <= 2 && (40 ... 80).contains(frame.width) ? frame : nil
        }
        if self.frame != circle { self.frame = circle }
    }
}

extension EnvironmentValues {
    @Entry public var cmuxMobileSearchButton: SearchButtonPlace?
}
#endif
