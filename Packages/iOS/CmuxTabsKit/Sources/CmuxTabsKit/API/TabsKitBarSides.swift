#if os(iOS)
import SwiftUI

/// The top bar's two side circles as the kit draws them now: Back (leaving the tab) on the
/// leading side and Tabs on the trailing side, in the `TabsView`'s own space (the full screen:
/// it ignores the safe area). A host that pushes the tabs on a navigation stack reads them to
/// draw the bar's circles in place while the push or pop moves the page, so they stay put and
/// morph from or into its own bar's buttons as a system bar's do (I38, Aziz 2026-12-03: "their
/// toolbars morphed and the overall navigation was seamless"). Nil sides are not on screen
/// (another history style, the collapsed pill, editing, the grid).
public struct TabsKitBarSides: Equatable, Sendable {
    public var back: CGRect?
    public var tabs: CGRect?
    /// The appearance the bar draws its circles in (a top bar over a dark page band is dark).
    public var dark: Bool
    /// The kit draws them itself now (`tabsKitHidesBarSides` is off): a host that drew them
    /// across a transition stops once this reads true, so the circles are never gone between.
    public var shown: Bool

    public init(back: CGRect?, tabs: CGRect?, dark: Bool, shown: Bool = true) {
        self.back = back
        self.tabs = tabs
        self.dark = dark
        self.shown = shown
    }

    /// Back's glyph, as the kit draws it.
    public static let backSymbol = "chevron.left"
    public static let backGlyph = Font.system(size: 19, weight: .medium)
    /// Tabs's glyph, as the kit draws it.
    public static let tabsSymbol = "square.on.square"
    public static let tabsGlyph = Font.system(size: 22.2, weight: .regular)
}

struct TabsKitBarSidesPreferenceKey: PreferenceKey {
    static let defaultValue: TabsKitBarSides? = nil
    static func reduce(value: inout TabsKitBarSides?, nextValue: () -> TabsKitBarSides?) {
        value = value ?? nextValue()
    }
}

extension EnvironmentValues {
    /// The host draws the bar's side circles itself for now (a navigation transition): the kit
    /// keeps their place and touches but draws them clear. `TabsKitBarSides` says where they are.
    @Entry public var tabsKitHidesBarSides = false
}

extension View {
    /// Host side: the bar's side circles below this view, whenever they move, show or hide.
    public func onTabsKitBarSidesChange(_ action: @escaping @MainActor (TabsKitBarSides?) -> Void) -> some View {
        onPreferenceChange(TabsKitBarSidesPreferenceKey.self) { value in
            MainActor.assumeIsolated { action(value) }
        }
    }
}
#endif
