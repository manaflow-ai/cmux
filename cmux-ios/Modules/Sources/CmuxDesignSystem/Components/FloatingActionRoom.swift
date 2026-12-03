import SwiftUI

// Room for a `FloatingActionButton`: what a list under the button leaves free below its last row,
// so that row scrolls clear of it. The host of the button sets the environment value; the list
// reads it. From the current app's `CmuxMobileDesign/FloatingBottomRoom.swift` and
// `CmuxMobileWorkspaces/NewTaskFloatingButton.swift` (`room`).

extension Sizing {
    /// The floating action circle plus its gap above the tab bar.
    public static let floatingActionRoom: CGFloat = floatingAction + floatingActionGap
}

extension EnvironmentValues {
    /// The height a list leaves free under its last row for a button floating over its bottom
    /// edge. Zero: nothing floats there.
    @Entry public var floatingBottomRoom: CGFloat = 0
}
