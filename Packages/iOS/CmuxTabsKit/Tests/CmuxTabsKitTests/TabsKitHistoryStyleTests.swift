@testable import CmuxTabsKit
import Foundation
import Testing

/// A workspace web tab: Back always works (it leaves), the page may or may not have history.
private func tab(pageBack: Bool, forward: Bool, features: TabsKitTabFeatures = .web) -> TabsKitTab {
    TabsKitTab(id: "t", kind: .web, title: "A", address: .url(display: "cmux.dev", editingText: "https://cmux.dev/a"),
               navigation: TabsKitNavigationState(canGoBack: true, canGoForward: forward, canGoBackInPage: pageBack),
               features: features)
}

struct TabsKitHistoryStyleTests {
    /// Unknown, empty and missing names fall back to what ships: the Thumb Dock.
    @Test func namesFallBackToShipped() {
        #expect(TabsKitHistoryStyle.shipped == .dock)
        #expect(TabsKitHistoryStyle.named(nil) == .dock)
        #expect(TabsKitHistoryStyle.named("") == .dock)
        #expect(TabsKitHistoryStyle.named("nope") == .dock)
        #expect(TabsKitHistoryStyle.named("today") == .today)
        #expect(TabsKitHistoryStyle.named(" Dock ") == .dock)
        let defaults = UserDefaults(testSuiteName: "tabs-history-style-tests")!
        defaults.removePersistentDomain(forName: "tabs-history-style-tests")
        #expect(TabsKitHistoryStyle.current(defaults: defaults) == .dock)
        // The developer switch `tabs.history` (CmuxMobileModel's DevSwitches catalog).
        #expect(TabsKitHistoryStyle.defaultsKey == "devswitch.tabs.history")
    }

    /// I30 (Aziz, cmux INTERNAL): with the horizontal tabs, a browser's ‹ › showed at the page's
    /// top left instead of in its bottom row. A tab whose accessory row draws them gets no dock
    /// under the paged strip; without the strip, or for any other tab, the dock is as before.
    @Test func anAccessoryRowOwnsTheHistoryUnderTheStrip() {
        let browser = tab(pageBack: true, forward: true, features: [.web, .accessoryHistory])
        #expect(!PageHistoryControls(style: .dock, tab: browser, editing: false, accessoryOwnsHistory: true).dock)
        #expect(PageHistoryControls(style: .dock, tab: browser, editing: false, accessoryOwnsHistory: false).dock)
        let other = tab(pageBack: true, forward: true)
        #expect(PageHistoryControls(style: .dock, tab: other, editing: false, accessoryOwnsHistory: true).dock)
        // The enabled states still follow the page (the row reads the same navigation).
        let owned = PageHistoryControls(style: .dock, tab: browser, editing: false, accessoryOwnsHistory: true)
        #expect(owned.backEnabled && owned.forwardEnabled)
    }

    /// Only today's Back walks the page; every prototype keeps Back for leaving.
    @Test func onlyTodayWalksThePage() {
        #expect(!TabsKitHistoryStyle.today.backLeaves)
        for style in TabsKitHistoryStyle.allCases where style != .today { #expect(style.backLeaves) }
    }

    /// The page menu's row cycles through every style and comes back.
    @Test func nextCyclesAll() {
        var seen: [TabsKitHistoryStyle] = []
        var s = TabsKitHistoryStyle.today
        for _ in TabsKitHistoryStyle.allCases { seen.append(s); s = s.next }
        #expect(s == .today && Set(seen).count == TabsKitHistoryStyle.allCases.count)
    }

    /// `canGoBackInPage` defaults to `canGoBack` for sources that do not split them.
    @Test func pageBackDefaultsToBack() {
        #expect(TabsKitNavigationState(canGoBack: true).canGoBackInPage)
        #expect(!TabsKitNavigationState(canGoBack: true, canGoBackInPage: false).canGoBackInPage)
    }

    /// Each style shows its own control, and only while the page has history.
    @Test func controlsPerStyle() {
        let fresh = tab(pageBack: false, forward: false)
        let deep = tab(pageBack: true, forward: false)
        let both = tab(pageBack: true, forward: true)
        let fwd = tab(pageBack: false, forward: true)

        #expect(PageHistoryControls(style: .today, tab: both, editing: false)
            == PageHistoryControls(style: .today, hasHistory: true, canGoBackInPage: true, canGoForward: true, editing: false))
        let today = PageHistoryControls(style: .today, tab: both, editing: false)
        #expect(!today.splitCapsule && !today.inAddress && !today.dock && !today.holdDot)

        #expect(!PageHistoryControls(style: .split, tab: fresh, editing: false).splitCapsule)
        #expect(PageHistoryControls(style: .split, tab: deep, editing: false).splitCapsule)
        #expect(PageHistoryControls(style: .split, tab: fwd, editing: false).splitCapsule)
        #expect(!PageHistoryControls(style: .split, tab: deep, editing: true).splitCapsule)

        // The address chevrons stay put on a web tab (dimmed), so the label never jumps.
        let addressFresh = PageHistoryControls(style: .address, tab: fresh, editing: false)
        #expect(addressFresh.inAddress && !addressFresh.backEnabled && !addressFresh.forwardEnabled)

        #expect(!PageHistoryControls(style: .dock, tab: fresh, editing: false).dock)
        let dock = PageHistoryControls(style: .dock, tab: fwd, editing: false)
        #expect(dock.dock && !dock.backEnabled && dock.forwardEnabled)

        #expect(!PageHistoryControls(style: .hold, tab: fresh, editing: false).holdDot)
        #expect(PageHistoryControls(style: .hold, tab: deep, editing: false).holdDot)
    }

    /// A tab without history (a terminal, a note) never shows page controls.
    @Test func noHistoryNoControls() {
        let terminal = tab(pageBack: true, forward: true, features: [.pageMenu])
        for style in TabsKitHistoryStyle.allCases {
            let c = PageHistoryControls(style: style, tab: terminal, editing: false)
            #expect(!c.splitCapsule && !c.inAddress && !c.dock && !c.holdDot && !c.backEnabled && !c.forwardEnabled)
        }
    }
}
