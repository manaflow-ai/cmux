#if os(iOS)
import SwiftUI
import UIKit

/// Colors, metrics and springs for the whole kit. The defaults are measured
/// Mobile Safari values (iOS 26/27 compact layout, 402 x 874 pt reference
/// screen) with one accent; override any of them and inject the theme with
/// `.tabsKitTheme(_:)`.
public struct TabsKitTheme: Sendable {
    public var colors: Colors
    public var metrics: Metrics
    public var motion: Motion

    /// The kit's own tokens, one value for every reader (`EnvironmentValues.tabsKitTheme`).
    public static let standard = TabsKitTheme()

    public init(colors: Colors = Colors(), metrics: Metrics = Metrics(), motion: Motion = Motion()) {
        self.colors = colors
        self.metrics = metrics
        self.motion = motion
    }

    /// Safari color tokens.
    public struct Colors: Sendable {
        public var label = Colors.pair(0x000000, 0xFFFFFF)
        /// A disabled glyph on an opaque surface (menus). On glass, `tabsKitHistoryGlyph(enabled:)`.
        public var glyphDisabled = Colors.pair(0xC5C5C7, 0x5B5B5D)
        public var secondaryLabel = Colors.pair(0x3C3C43, 0xEBEBF5, lightAlpha: 0.6, darkAlpha: 0.6)
        /// Behind pages (start page, swipe gaps, placeholder cards).
        public var pageBackground = Colors.pair(0xF2F2F7, 0x000000)
        /// Tab grid wallpaper, top and bottom of the gradient.
        public var overviewTop = Colors.pair(0xECDFD3, 0x1A1918)
        public var overviewBottom = Colors.pair(0xD2D3DB, 0x0B0B0D)
        /// Card close circle: #F2F2F7 over a white card, white 8 % over a
        /// dark one; the cross is mid gray.
        /// Dark values from a device screenshot (opaque #3E3E3F, cross #A7A7A9).
        public var cardCloseFill = Colors.pair(0xF2F2F7, 0x3E3E3F, lightAlpha: 0.94, darkAlpha: 1)
        public var cardCloseGlyph = Colors.pair(0x7E7E83, 0xA7A7A9)
        public var separator = Colors.pair(0x3C3C43, 0x545458, lightAlpha: 0.18, darkAlpha: 0.5)
        /// The one hue: progress line and the Done button (Safari's #0088FF;
        /// cmux uses its highlight blue).
        public var accent = Colors.pair(0x0869CB, 0x0869CB)
        /// Select Tabs: a selected card's mark and outline, and the check drawn on the mark. Nil:
        /// the accent. A host whose accent is a quiet neutral sets a pair that stands out from
        /// the grid's wallpaper and from a page of either brightness.
        public var selectionFill: Color? = nil
        public var selectionGlyph = Color.white

        public init() {}

        /// A light/dark pair from hex values.
        public static func pair(_ light: UInt32, _ dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
            Color(uiColor: UIColor { trait in
                let hex = trait.userInterfaceStyle == .dark ? dark : light
                let a = trait.userInterfaceStyle == .dark ? darkAlpha : lightAlpha
                return UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                               blue: CGFloat(hex & 0xFF) / 255, alpha: a)
            })
        }
    }

    /// Toolbar, menu and card metrics (points; 402 pt wide reference screen).
    /// The tab grid's geometry is fixed by the measured layout (OverviewLayout).
    public struct Metrics: Sendable {
        /// The screen edge the page toolbar (back, address capsule, tabs) sits on.
        /// Safari's default is the bottom; an app whose bottom belongs to a composer
        /// puts it at the top, where it never hides behind the keyboard.
        public var barEdge: TabsKitBarEdge = .bottom
        /// With a top bar, where the page's Thumb Dock (‹ ›) sits. `.bottom` (the default) keeps
        /// Safari's thumb row at the bottom edge; `.top` rests the dock one row under the bar, lined
        /// up with Back, where the keyboard never reaches. The grid keeps Safari's bottom bar, (+),
        /// "N Tabs" and Done, in both (Aziz, 2026-12-04: the + "should remain in the bottom left").
        /// A bottom bar ignores it.
        public var controlsEdge: TabsKitBarEdge = .bottom
        /// What the top bar's middle shows: Safari's address capsule, or the paged strip of the
        /// workspace's tabs, pane by pane (`pagedTabs`, Conductor's horizontal tabs). The grid, Back and
        /// Tabs stay as they are in both.
        public var toolbarStyle: TabsKitToolbarStyle = .address
        /// The paged strip's chips (Conductor's iPhone toolbar measured at 3x, scaled to the kit's
        /// 48 pt controls): 40 pt glass capsules 10 pt apart, 16 pt side padding, an 8 pt gap
        /// between the glyph and a 15 pt medium title, at most 200 pt wide.
        public var stripChipHeight: CGFloat = 42
        public var stripChipGap: CGFloat = 10
        public var stripChipPadding: CGFloat = 16
        public var stripChipIconGap: CGFloat = 7
        public var stripChipFont: CGFloat = 15
        public var stripChipMaxWidth: CGFloat = 200
        /// The strip runs under Back and Tabs; over this many points from each end its chips
        /// fade out (Conductor's chips are gone at the back circle's edge, solid about 30 pt in).
        public var stripEdgeFade: CGFloat = 30
        /// How the paged strip jumps many tabs at once (`TabsKitQuickSlide`); off keeps the strip
        /// as it is. Only with `toolbarStyle == .pagedTabs`.
        public var quickSlide: TabsKitQuickSlide = .off
        /// How the dock's preview card becomes the page when the finger lifts (`TabsKitQuickSlideLanding`).
        public var quickSlideLanding: TabsKitQuickSlideLanding = .snapshot
        /// The strip along the leading edge where a page swipe to the next tab never starts: the
        /// host's back swipe starts there (`ContentPaging`; set it to that swipe's own strip).
        public var pageSwipeEdge: CGFloat = 20
        /// The host's own navigation bar shows over the kit, and Back and Tabs are its items: UIKit
        /// then morphs them into the items of the screen before and after on a push or pop, as Mail's
        /// and Conductor's bars do (Aziz, 2026-12-06). The kit draws neither circle on the page,
        /// keeps its top row in that bar's row (under the status bar, not under the bar), and draws
        /// only what sits between them: the paged strip or the address. Top bar only.
        public var hostBar: Bool = false
        /// The host hides every bar under the kit while it shows (the root tab bar of a stack the kit
        /// is pushed on), so the kit's bottom inset is the window's own (the home indicator's) from the
        /// first frame. Without it a pushed page's first layout passes still counted the tab bar the
        /// push was hiding: the accessory sat 49 pt high for a frame, and a page that centers on the
        /// room above it (the new-chat prompt) glided 25 pt down through the push.
        public var ownsBottomEdge: Bool = false
        /// The host keeps the native row but delegates the two buttons to the
        /// strip so all three pieces of glass share the page's appearance.
        public var stripButtonIDs: (exit: String, tabs: String)?
        /// The top bar's distance below the status bar.
        public var topBarGap: CGFloat = 2
        /// A full-screen bar reserves at least 20 pt. A bar inside a split column can start
        /// directly below the system tab bar, which already cleared the status bar.
        public var minimumTopInset: CGFloat = 20
        /// The top bar's side inset: the grid header's (20), so Back sits in one place on page and grid.
        public var topSideInset: CGFloat = 20
        /// Toolbar side inset (34).
        public var sideInset: CGFloat = 34
        /// Glass circle diameter and bar height (48).
        public var control: CGFloat = 48
        /// The top-left circle that leaves the tab (``TabsDataSource/leave(_:)``): its symbol and
        /// VoiceOver label. A pushed page keeps Back's chevron; a page that is the detail of a
        /// split view (the list beside it, as on the Mac) shows the sidebar toggle instead.
        public var exitSymbol: String = "chevron.left"
        public var exitLabel: String = "Back"
        public var exitHint: String = "Leaves the tab"
        /// The page's leading safe-area inset is under an opaque column beside it (a split view's
        /// sidebar, the Workspaces list): the page there is never seen. With regular-width cards
        /// (`OverviewLayout.coveredLeading`) the zoom and the quick slide dock's landing run from
        /// what is seen of the page, square where it meets the column, so no frame shows the empty
        /// page from under the list.
        public var leadingInsetCovered = false
        /// Gap between circles and the capsule (8).
        public var gap: CGFloat = 8
        /// Extra width of the back pill when forward history exists.
        public var forwardExtra: CGFloat = 40
        /// Address label size, expanded (17 pt medium).
        public var urlFont: CGFloat = 17
        /// Collapsed label scale (69 -> 51 pt wide).
        public var collapsedScale: CGFloat = 0.74
        /// Collapsed pill: text + 2 x 19 pt, 32 high, 14 pt above the screen bottom.
        public var pillPadding: CGFloat = 19
        public var pillHeight: CGFloat = 32
        public var pillBottom: CGFloat = 14
        /// Progress line along the capsule bottom.
        public var progressHeight: CGFloat = 2
        /// Finger travel down that collapses the bar and up that expands it.
        public var collapseThreshold: CGFloat = 15
        public var expandThreshold: CGFloat = 6
        /// Editing with a software keyboard: 8 pt insets and gap above the keyboard.
        public var editInset: CGFloat = 8
        /// Display corner radius for full-screen pages in zooms and swipes.
        public var screenRadius: CGFloat = 55
        /// Card close button (22 pt circle).
        public var cardClose: CGFloat = 22
        /// The grid's top controls (More, Select's Close | More and Done, and an
        /// app's Back beside them): the bottom bar's 48 pt glass circle, so the
        /// top and bottom toolbars read as one size.
        public var overviewTopControl: CGFloat = 48
        /// Glyph of a toolbar circle's chevron or ellipsis (19 pt medium, the
        /// bottom bar's back and forward); a Done checkmark is 20 pt semibold.
        public var toolbarGlyph: CGFloat = 19
        public var doneGlyph: CGFloat = 20
        public var titleRow: CGFloat = 23
        /// Page menu.
        public var menuWidth: CGFloat = 250
        public var menuRadius: CGFloat = 32
        public var menuRow: CGFloat = 42
        public var menuGroupGap: CGFloat = 21

        public init() {}

        /// Where a top row's first control starts: `topSideInset`, past the window's top-leading
        /// corner (`GeometryProxy.containerCornerInsets.topLeading`) when that corner reaches down
        /// to the row (`rowY`, its top in window points). On iPad the window controls (close,
        /// minimize, arrange) sit in that corner over an iPhone app's window, and a navigation bar
        /// moves its leading items clear of them the same way; on iPhone the corner is empty.
        /// The page's Back, the grid's Back and Select's Close use it, so they stay in one place.
        public func topLeading(rowY: CGFloat, corner: CGSize) -> CGFloat {
            corner.width > 0 && corner.height > rowY ? topSideInset + corner.width : topSideInset
        }

        /// The window's top-leading corner a top row clears (`topLeading`), its first control
        /// `topSideInset` in (`LeadingCornerRoom.cornerToClear`).
        public func cornerToClear(_ corner: CGSize, room: CGFloat?) -> CGSize {
            LeadingCornerRoom.cornerToClear(corner, room: room, sideInset: topSideInset)
        }
    }

    /// Springs fitted to the Safari reference recordings. The tab zoom's
    /// springs live with its state machine (`ZoomSpring`).
    public struct Motion: Sendable {
        /// Toolbar collapse on scroll down (0.39 / 0.86).
        public var collapse = Animation.spring(response: 0.39, dampingFraction: 0.86)
        /// Expand on scroll up (0.385 / 0.880).
        public var expandScroll = Animation.spring(response: 0.385, dampingFraction: 0.88)
        /// Expand on tapping the pill (0.390 / 0.879).
        public var expandTap = Animation.spring(response: 0.39, dampingFraction: 0.88)
        /// Side buttons: gone by about 105 ms on collapse; on expand they
        /// start about 90 ms in and ease out.
        public var sideOut = Animation.linear(duration: 0.10)
        public var sideIn = Animation.easeOut(duration: 0.23).delay(0.09)
        /// Address field rides with the keyboard.
        public var keyboard = Animation.spring(response: 0.35, dampingFraction: 1)
        /// Go: field back into the toolbar.
        public var editEnd = Animation.spring(response: 0.30, dampingFraction: 1)
        /// Page menu glass morph.
        public var menu = Animation.spring(response: 0.40, dampingFraction: 0.78)
        /// Card reflow after closing a tab (0.427 / 0.89, x and y).
        /// Card reflow after a close: Safari's own reflow curve replayed
        /// (`SafariCurve.reflow`; fitted springs stayed 1-2 frames off).
        public var reflow = Animation(SafariCurveAnimation(curve: .reflow))
        /// Toolbar swipe snap.
        public var swipe = Animation.spring(response: 0.40, dampingFraction: 0.9)

        public init() {}

        /// Reduce Motion swaps every spatial animation for a short crossfade.
        @MainActor public func resolve(_ animation: Animation) -> Animation {
            UIAccessibility.isReduceMotionEnabled ? .easeInOut(duration: 0.18) : animation
        }
    }
}

/// What the page toolbar's middle shows (`TabsKitTheme.Metrics.toolbarStyle`).
public enum TabsKitToolbarStyle: Sendable, Equatable {
    /// Safari's address capsule (title, subtitle, page menu, reload).
    case address
    /// A paged horizontal strip of the workspace's tabs, pane by pane: the active tab's chip sits in
    /// the middle, a drag pages the strip one chip at a time and the page follows it 1:1, and
    /// the strip's ends fade under the bar's side buttons (the native scroll edge effect).
    /// Only with `barEdge == .top`; a bottom bar keeps the address capsule.
    case pagedTabs
}

/// Where the page toolbar sits (`TabsKitTheme.Metrics.barEdge`).
public enum TabsKitBarEdge: Sendable, Equatable {
    /// Safari's bottom toolbar; it hides behind a software keyboard.
    case bottom
    /// Under the status bar; a page's accessory (a composer) owns the bottom edge.
    case top
}

/// How the `dock` quick slide's preview card becomes the page when the finger lifts (developer switch
/// `devswitch.tabs.quickSlideLanding`). Every one starts from the card's rect as it was on screen at
/// the lift and grows it into the screen on one spring with no bounce, the page drawn at its own
/// proportions at every step (Aziz, 2026-12-03: the card "ends up in the wrong place and wrong scale").
public enum TabsKitQuickSlideLanding: String, Sendable, Equatable, CaseIterable {
    /// The card grows with the tab's frozen picture; the tab is opened under it once it covers the
    /// screen, and the picture fades into the live page.
    case snapshot
    /// The same, but the tab is opened at the lift, under the growing card, so its page has drawn
    /// before the picture fades into it.
    case early
    /// The card grows with the tab's live card (drawn at every size, not a picture scaled up), and
    /// fades into the page once it covers the screen.
    case live

    /// Its name in Settings and the switch's catalog.
    public var label: String {
        switch self {
        case .snapshot: "Frozen picture, opens at the end"
        case .early: "Frozen picture, opens at the lift"
        case .live: "Live card, opens at the end"
        }
    }
}

extension TabsKitTheme.Metrics {
    /// The page's dock rests under the top bar (`barEdge` and `controlsEdge` both `.top`).
    var controlsAtTop: Bool { barEdge == .top && controlsEdge == .top }
}

/// A quick slide for the paged strip: one gesture that jumps to any tab of the pane, the last
/// tab and New Tab included, as the Contacts index rail jumps to a letter. Prototypes, picked
/// with the `devswitch.tabs.quickSlide` switch (`rawValue`).
public enum TabsKitQuickSlide: String, Sendable, Equatable, CaseIterable {
    case off
    /// An index rail on the screen's trailing edge, one cell per tab (Contacts' section index):
    /// touch it and slide; a bubble names the tab under the finger.
    case rail
    /// Hold the strip, then slide: it turns into a scrubber across the bar, every tab a tick,
    /// with a magnified preview of the tab under the finger below it.
    case scrub
    /// Pull the strip down: the pane's tabs drop out of the bar as tiles; keep sliding onto
    /// one and lift.
    case drop
    /// The strip without its one-chip cap: a throw carries over many chips, a hard throw goes
    /// to the end, a slow drag out onto New Tab opens one.
    case fling
    /// Hold the strip: it opens into a dock of the pane's tabs under the bar that magnifies around
    /// the finger like the macOS Dock, following it on a spring, with a live preview of the tab
    /// under it; lift and the preview grows into that tab.
    case dock

    /// Its name in Settings and the switch's catalog.
    public var label: String {
        switch self {
        case .off: "Off"
        case .rail: "Edge index rail"
        case .scrub: "Hold-and-scrub strip"
        case .drop: "Pull-down tab drawer"
        case .fling: "Momentum fling"
        case .dock: "Fisheye dock"
        }
    }
}

extension EnvironmentValues {
    /// The kit's theme (`.tabsKitTheme(_:)`). The default is one stored value: `@Entry` evaluates
    /// its default on every read, and two `TabsKitTheme()` are never equal (their colors are new
    /// objects), so every view reading it ran again with each change of the environment above it.
    @Entry public var tabsKitTheme = TabsKitTheme.standard
    /// The screen's top-leading container corner (`GeometryProxy.containerCornerInsets`) a top row
    /// clears (`Metrics.cornerToClear`): the iPad window controls over an iPhone app's window, empty
    /// on iPhone and iPhone Duo. `TabsView` sets it; the top row's leading controls start past it
    /// (`ToolbarLayout.topLeading`).
    @Entry var tabsKitLeadingCorner: CGSize = .zero
}

extension View {
    /// Sets the theme of the `TabsView` below.
    public func tabsKitTheme(_ theme: TabsKitTheme) -> some View {
        environment(\.tabsKitTheme, theme)
    }

    /// A back or forward glyph on glass: the label tint, or, with nowhere to go, the system's
    /// disabled tint (`.tertiary`, vibrant on the glass: what a disabled `UIBarButtonItem` draws and
    /// Safari's own ‹ › show), so the chevron stays plainly there but reads as off. Not
    /// `colors.glyphDisabled`: that fixed gray was measured over Safari's old opaque bar and sat
    /// about as bright as the Liquid Glass under it (Aziz, 2026-12-04: "too obscured").
    public func tabsKitHistoryGlyph(enabled: Bool) -> some View {
        modifier(HistoryGlyphTint(enabled: enabled))
    }
}

private struct HistoryGlyphTint: ViewModifier {
    let enabled: Bool
    @Environment(\.tabsKitTheme) private var theme

    func body(content: Content) -> some View {
        content.foregroundStyle(enabled ? AnyShapeStyle(theme.colors.label) : AnyShapeStyle(.tertiary))
    }
}
#endif
