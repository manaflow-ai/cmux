#if os(iOS)
import SwiftUI
import UIKit

extension UIEdgeInsets {
    /// SwiftUI's directional insets as UIKit's physical ones: `leading` is the left edge in a
    /// left-to-right layout and the right edge in a right-to-left one. A TabsKit page's context
    /// carries the screen's side safe-area insets this way (iPhone Duo's vertical bar on one side);
    /// each side stays its own, never mirrored.
    public init(_ insets: EdgeInsets, layoutDirection: LayoutDirection) {
        let rightToLeft = layoutDirection == .rightToLeft
        self.init(top: insets.top, left: rightToLeft ? insets.trailing : insets.leading,
                  bottom: insets.bottom, right: rightToLeft ? insets.leading : insets.trailing)
    }
}
#endif
