import SwiftUI
import UIKit

/// The line between two rows of a plain list (Chiefs, Workspaces), as the system's plain list
/// draws it: the system's separator color, 1 pt tall (3 px at 3x, measured on iOS 26.5), from
/// `leading` to `trailing` short of the row's trailing edge.
///
/// A row draws it on its own bottom edge (the list draws none: a list separator asks each hosted
/// row for its inset on every layout). It is the system's color, not `Palette.separator`, which is
/// the opaque stroke of cards and fields: on black the system's reads #2A2A2C, the stroke #38383A.
public struct ListSeparator: View {
    /// The line's height.
    public static let height: CGFloat = 1

    let leading: CGFloat
    let trailing: CGFloat

    public init(leading: CGFloat, trailing: CGFloat = 0) {
        self.leading = leading
        self.trailing = trailing
    }

    public var body: some View {
        Rectangle()
            .fill(Color(uiColor: .separator))
            .frame(height: Self.height)
            .padding(.leading, leading)
            .padding(.trailing, trailing)
            .accessibilityHidden(true)
    }
}
