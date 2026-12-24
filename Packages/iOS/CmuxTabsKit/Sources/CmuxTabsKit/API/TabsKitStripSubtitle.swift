#if os(iOS)
import SwiftUI

extension EnvironmentValues {
    /// A line under the title of the strip's chip in the middle (`PagedTabStrip`): what the page's bar
    /// says about the whole set of tabs (a workspace's agents, its Mac, its tab count), as a channel
    /// header's second line does. Nil: the chips show their titles alone. Set it with
    /// `.tabsKitStripSubtitle { ... }`.
    @Entry public var tabsKitStripSubtitle: AnyView? = nil
}

extension View {
    /// The line under the middle chip's title in the page's strip (`tabsKitStripSubtitle`). It is drawn
    /// in the chip, at the strip's small size, and fades with the chip as it leaves the middle; a line
    /// wider than the chip is the view's to shorten (`ViewThatFits`) or truncate.
    public func tabsKitStripSubtitle<Subtitle: View>(@ViewBuilder _ subtitle: () -> Subtitle) -> some View {
        environment(\.tabsKitStripSubtitle, AnyView(subtitle()))
    }
}
#endif
