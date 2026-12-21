#if os(iOS)
import CmuxTabsKit
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileLinkFFI
import CmuxMobileModel
import CmuxMobileScreenSharing
import Observation
import QuartzCore
import OSLog
import SwiftUI
import UIKit

/// A browser tab's bottom row while the top bar shows the paged strip of tabs: the old
/// bottom toolbar's row (11-22, before the bar moved to the top), its spacing, heights and
/// glass, with the Keyboard toggle where Tabs sat (Tabs is in the top bar now):
///
///     [‹ ›] [ ≡  address  ↻ ] [⌨]
///
/// All three are the bar's control height (48 pt) on one center line, 34 pt in from the
/// sides with 8 pt between them, the row's bottom `max(safeBottom, 20)` above the screen's
/// (the old bar's); the address flexes. The address capsule is the old bar's: the page menu
/// at its leading end (it grows up from the capsule), the host in the middle (a tap opens the
/// address field with the page's URL and suggestions), reload or stop at its trailing end and
/// the load progress along its bottom. ‹ › is always there for a page with history (a side
/// it cannot go to is dimmed), so the address never changes width as the page navigates.
/// Keyboard shows only for a streamed page. While the streamed page's keyboard shows, the
/// row steps aside: the key bar above the keyboard is the only row there, its Hide Keyboard
/// on the toggle's spot.
///
/// On a wide window (iPhone Duo's inner display, iPad) the same row sits under the tab strip
/// instead (`atTop`), where Safari keeps its address field and ‹ › on those displays: the
/// page starts under it, the page menu drops down from it and it stays while the streamed
/// page's keyboard shows (the key bar is far from it).
struct BrowserBottomRow: View {
    let tab: TabsKitTab
    /// The streamed page whose keyboard the trailing toggle shows (nil: a local web view).
    let streamed: StreamedBrowserModel?
    let onBack: () -> Void
    let onForward: () -> Void
    let onAddress: () -> Void
    /// Opens the page menu out of the address capsule (its frame in `TabsKitContentContext.coordinateSpace`).
    var onMenu: (CGRect) -> Void = { _ in }
    var onReload: () -> Void = {}
    /// The page menu is open: the capsule's menu and reload glyphs dim, as the bar's did.
    var menuOpen = false
    /// The home indicator's inset (the accessory row already rests on it).
    var safeBottom: CGFloat = 0
    /// Under the tab strip on a wide window, not above the home indicator.
    var atTop = false
    @Environment(\.tabsKitTheme) private var theme
    /// The address capsule in the tabs screen's space: where the page menu grows from.
    @State private var addressFrame: CGRect = .zero

    /// The row's sizes, from the kit's bottom-bar metrics (`TabsKitTheme.Metrics`).
    struct Metrics: Equatable {
        var control: CGFloat
        var side: CGFloat
        var gap: CGFloat
        var forwardExtra: CGFloat
        /// Room under the row, above the home indicator's inset: the old bar's bottom edge was
        /// `max(safeBottom, 20)` above the screen's.
        var bottom: CGFloat

        init(_ m: TabsKitTheme.Metrics, safeBottom: CGFloat = 0, atTop: Bool = false) {
            control = m.control
            // Under the strip the row lines up with the strip's own sides, as Safari's toolbar does.
            side = atTop ? m.topSideInset : m.sideInset
            gap = m.gap
            forwardExtra = m.forwardExtra
            bottom = atTop ? 0 : max(0, 20 - safeBottom)
        }

        /// ‹ › as one capsule: the old bar's back | forward capsule.
        var historyWidth: CGFloat { control + forwardExtra }
        /// The old capsule's trailing reload / stop slot (its leading page-menu slot is `control`).
        var reloadWidth: CGFloat { 44 }

        /// The three frames in a row `width` wide whose controls are `control` tall from y 0.
        func frames(width: CGFloat, history: Bool, keyboard: Bool) -> (history: CGRect?, address: CGRect, keyboard: CGRect?) {
            let h = history ? CGRect(x: side, y: 0, width: historyWidth, height: control) : nil
            let k = keyboard ? CGRect(x: width - side - control, y: 0, width: control, height: control) : nil
            let minX = h.map { $0.maxX + gap } ?? side
            let maxX = k.map { $0.minX - gap } ?? width - side
            return (h, CGRect(x: minX, y: 0, width: max(0, maxX - minX), height: control), k)
        }

        /// The address label's slot inside a capsule `address`: the middle, clear of the page-menu
        /// and reload slots at the ends (the old capsule's). A placeholder has neither, so it keeps
        /// half a slot at each end.
        func labelFrame(in address: CGRect, slots: Bool) -> CGRect {
            let inset = labelInset(slots: slots)
            return CGRect(x: address.minX + inset, y: address.minY, width: max(0, address.width - 2 * inset), height: address.height)
        }

        func labelInset(slots: Bool) -> CGFloat { slots ? control : control / 2 }
    }

    /// A browser page's insets under this row: the bottom is the old bottom bar's
    /// (`ToolbarLayout.barInset`), the row's top less 8 pt, so the page ends 8 pt above the row as
    /// it ended above that bar, and a streamed page's picture is never under the row.
    static func pageInsets(_ insets: EdgeInsets, metrics m: TabsKitTheme.Metrics) -> EdgeInsets {
        var insets = insets
        insets.bottom = max(insets.bottom, 20) + m.control + 8
        return insets
    }

    /// The address capsule's widest at the top: Safari's on iPhone Duo's inner display turned
    /// sideways (about 360 pt of 951; 240 pt of 669 upright, where the row's own room is the limit).
    static let topAddressMaxWidth: CGFloat = 360

    /// A browser page's insets under the row at the top (`atTop`): the page starts 8 pt under
    /// the row, as it starts 8 pt under the bar.
    static func topPageInsets(_ insets: EdgeInsets, metrics m: TabsKitTheme.Metrics) -> EdgeInsets {
        var insets = insets
        insets.top += m.control + 8
        return insets
    }

    /// The page's Keyboard button and its key bar's Hide Keyboard line up with this row's toggle.
    static func controls(_ m: TabsKitTheme.Metrics) -> StreamedBrowserPage.Controls {
        let row = Metrics(m)
        return .init(size: row.control, side: row.side, bottomFloor: 0)
    }

    var body: some View {
        let m = Metrics(theme.metrics, safeBottom: safeBottom, atTop: atTop)
        let showsHistory = tab.features.contains(.history)
        // At the top the row is nowhere near the keyboard's key bar: it stays.
        let typing = !atTop && streamed?.keyboard == true
        Group {
            if atTop {
                // Safari's toolbar on a wide window: ‹ › at the leading end, the address centered and
                // no wider than Safari's (`topAddressMaxWidth`), the Keyboard toggle at the trailing end.
                ZStack {
                    HStack(spacing: m.gap) {
                        if showsHistory {
                            history(m)
                                .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .leading)))
                        }
                        Spacer(minLength: 0)
                        if let streamed { keyboard(streamed, m) }
                    }
                    address(m)
                        .frame(maxWidth: Self.topAddressMaxWidth)
                        // Clear of ‹ › on both sides, so it stays centered and never changes width.
                        .padding(.horizontal, m.historyWidth + m.gap)
                }
            } else {
                HStack(spacing: m.gap) {
                    if showsHistory {
                        history(m)
                            .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .leading)))
                    }
                    address(m)
                    // Kept while typing (the row fades as a whole), so the address never changes width.
                    if let streamed {
                        keyboard(streamed, m)
                    }
                }
            }
        }
        .padding(.horizontal, m.side)
        .padding(.bottom, m.bottom)
        .frame(height: m.control + m.bottom, alignment: .top)
        // Typing: the key bar is the row above the keyboard (this row would ride up over the page).
        .opacity(typing ? 0 : 1)
        .allowsHitTesting(!typing)
        .accessibilityHidden(typing)
        .animation(theme.motion.resolve(theme.motion.expandTap), value: showsHistory)
        // Out at once as the keyboard starts up; back once it is down (it rides the keyboard).
        .animation(theme.motion.resolve(typing ? Animation.easeOut(duration: 0.12) : Animation.easeIn(duration: 0.15).delay(0.22)), value: typing)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser.bottomRow")
    }

    /// ‹ › in one glass capsule, the old bottom bar's back | forward. A side with nowhere to go keeps
    /// its chevron in the system's disabled tint on the glass, as Safari's do (`tabsKitHistoryGlyph`).
    private func history(_ m: Metrics) -> some View {
        let half = m.historyWidth / 2
        let back = tab.navigation.canGoBackInPage, forward = tab.navigation.canGoForward
        return HStack(spacing: 0) {
            Button(action: onBack) {
                Image(systemName: "chevron.left").font(.system(size: theme.metrics.toolbarGlyph, weight: .medium))
                    .frame(width: half, height: m.control).contentShape(.rect)
            }
            .disabled(!back)
            .tabsKitHistoryGlyph(enabled: back)
            .accessibilityLabel("Page Back")
            Button(action: onForward) {
                Image(systemName: "chevron.right").font(.system(size: theme.metrics.toolbarGlyph, weight: .medium))
                    .frame(width: half, height: m.control).contentShape(.rect)
            }
            .disabled(!forward)
            .tabsKitHistoryGlyph(enabled: forward)
            .accessibilityLabel("Page Forward")
        }
        .buttonStyle(.cmuxPressGlass)
        .frame(width: m.historyWidth, height: m.control)
        .cmuxMobileGlassEffect(.regular.interactive(), in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Page history")
    }

    /// The address capsule: the old bar's. The page menu at its leading end, the host (or a
    /// magnifying glass and "Search or enter website") in the middle, reload or stop at its
    /// trailing end, and the load progress along its bottom.
    private func address(_ m: Metrics) -> some View {
        let slots = showsSlots
        let dim: Double = menuOpen ? 0.3 : 1
        return ZStack {
            Button(action: onAddress) {
                HStack(spacing: 5) {
                    if isPlaceholder || isSearch {
                        Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .medium))
                    }
                    Text(label).font(.system(size: theme.metrics.urlFont, weight: isPlaceholder ? .regular : .medium))
                        .lineLimit(1).truncationMode(.tail)
                }
                .foregroundStyle(isPlaceholder ? theme.colors.secondaryLabel : theme.colors.label)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
            }
            .buttonStyle(.cmuxPressGlass)
            // The label owns the middle; the slots at either end are the menu's and reload's.
            .padding(.horizontal, m.labelInset(slots: slots))
            .accessibilityIdentifier("browser.addressLabel")
            .accessibilityLabel(isPlaceholder ? "Search or enter website" : "Address, \(label)")

            if slots {
                // Leading page-menu slot (48 pt): the menu grows up out of this capsule.
                Button { onMenu(addressFrame) } label: {
                    PageMenuGlyph()
                        .fill(theme.colors.label)
                        .frame(width: 16.3, height: 12.3)
                        .offset(x: 0.7)
                        .frame(width: m.control, height: m.control)
                        .contentShape(.rect)
                }
                .buttonStyle(.cmuxPressGlass)
                .accessibilityLabel("Page Menu")
                .accessibilityIdentifier("browser.pageMenu")
                .opacity(dim)
                .frame(maxWidth: .infinity, alignment: .leading)

                // Trailing reload / stop slot (44 pt): the browser's own Reload control, the bar's (TabsKit `Toolbar`).
                Button(action: onReload) {
                    ZStack {
                        if loading {
                            Image(systemName: "xmark").transition(.opacity)
                        } else {
                            Image(systemName: "arrow.clockwise").transition(.opacity)
                        }
                    }
                    .offset(y: -1)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(theme.colors.label)
                    .frame(width: m.reloadWidth, height: m.control)
                    .contentShape(.rect)
                    .animation(theme.motion.resolve(.easeInOut(duration: 0.15)), value: loading)
                }
                .buttonStyle(.cmuxPressGlass)
                // retry-prompt-ok: the browser's Reload control, not a failure prompt; a reload re-runs the page on the Mac
                .accessibilityLabel(loading ? "Stop" : "Reload")
                .accessibilityIdentifier("browser.reload")
                .opacity(dim)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .frame(maxWidth: .infinity, minHeight: m.control, maxHeight: m.control)
        .overlay(alignment: .bottomLeading) {
            if let progress {
                GeometryReader { geo in
                    Rectangle().fill(theme.colors.accent)
                        .frame(width: geo.size.width * progress, height: theme.metrics.progressHeight)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .allowsHitTesting(false)
            }
        }
        .clipShape(.capsule)
        .cmuxMobileGlassEffect(.regular.interactive(), in: .capsule)
        .contentShape(.capsule)
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: TabsKitContentContext.coordinateSpace) }) { addressFrame = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser.bottomSearch")
    }

    /// Where Tabs sat in the old bar: shows the streamed page's keyboard. While it shows, the
    /// key bar above the keyboard has Hide Keyboard on this same line.
    private func keyboard(_ model: StreamedBrowserModel, _ m: Metrics) -> some View {
        Button {
            model.keyboard = true
        } label: {
            Image(systemName: "keyboard")
                .font(.system(size: theme.metrics.toolbarGlyph - 2, weight: .medium))
                .foregroundStyle(theme.colors.label)
                .frame(width: m.control, height: m.control)
                .contentShape(.circle)
        }
        .buttonStyle(.cmuxPressGlass)
        .cmuxMobileGlassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(Text("Keyboard"))
        .accessibilityIdentifier("browser.keyboard")
    }

    /// The page menu and reload slots show for a page with an address (the old capsule's rule).
    private var showsSlots: Bool {
        !isPlaceholder && tab.features.contains(.pageMenu) && tab.features.contains(.reload)
    }

    private var loading: Bool { tab.navigation.isLoading }

    private var isPlaceholder: Bool {
        if case .url = tab.address { return false }
        return true
    }

    private var isSearch: Bool {
        if case .url(_, _, let search) = tab.address { return search }
        return false
    }

    private var label: String {
        switch tab.address {
        case .url(let display, _, _): display
        case .placeholder(let text): text
        case .title: "Search or enter website"
        }
    }

    private var progress: Double? {
        tab.navigation.isLoading ? tab.navigation.progress : nil
    }
}
#endif
