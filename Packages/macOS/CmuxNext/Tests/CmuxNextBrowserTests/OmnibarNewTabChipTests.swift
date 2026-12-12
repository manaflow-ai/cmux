import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextBrowserCore
import CmuxNextTestSupport
import Foundation
import Testing

/// A New Tab's omnibar is fully blank, as Chrome's: the placeholder and the search icon, never the
/// internal page's chip (the terminal icon and "cmux"). Nightly 4620776893401 drew that chip
/// beside `chrome://newtab/` on every New Tab path (Cmd+T, Cmd+Shift+L, +, the palette;
/// https://github.com/manaflow-ai/cmux/issues/66268): #65292 read a missing New Tab rule answer as
/// "not the New Tab page", so the page classed as a cmux internal page. OmnibarNewTabEmptyTests pins
/// the text; this pins the chip, in the rule the bar draws from and in the bar itself.
@MainActor
@Suite(.closesItsWindows)
struct OmnibarNewTabChipTests {
    nonisolated static let newTabAddresses = OmnibarNewTabEmptyTests.internalNewTabAddresses

    private func expectBlank(_ indicator: PageInfoIndicator, _ comment: Comment) {
        #expect(indicator.symbol == PageInfoIndicator.searchSymbol, comment)
        #expect(indicator.label == nil, comment)
        #expect(indicator.symbol != PageInfoIndicator.productSymbol, comment)
        #expect(!indicator.isTriggerable, comment)
    }

    /// The page itself classes as no page (Page Info has nothing to describe), and the bar's button
    /// is the search icon alone at rest, focused by every source and with full URLs on.
    @Test(arguments: newTabAddresses)
    func aNewTabsChipIsTheSearchIconAlone(_ address: String) throws {
        let url = try #require(URL(string: address))
        for security in [BrowserSecurityState.none, .local, .secure] {
            #expect(PageInfoSite(url: url, security: security).kind == .empty, "\(address) \(security)")
        }
        for showsFullURLs in [false, true] {
            var state = OmnibarState(pageURL: url)
            state.showsFullURLs = showsFullURLs
            expectBlank(PageInfoIndicator.omnibar(state, security: .none), "\(address) rest full=\(showsFullURLs)")
            for focus in [OmnibarInput.FocusSource.keyboard, .programmatic, .mouse] {
                let focused = OmnibarReducer.reduce(state, .focusGained(focus), resolver: OmniboxResolver()).state
                expectBlank(PageInfoIndicator.omnibar(focused, security: .none), "\(address) focus=\(focus) full=\(showsFullURLs)")
                let left = OmnibarReducer.reduce(focused, .focusLost, resolver: OmniboxResolver()).state
                expectBlank(PageInfoIndicator.omnibar(left, security: .none), "\(address) blurred full=\(showsFullURLs)")
            }
        }
    }

    /// The drawn bar: a New Tab after a page shows no label, and its page-info button reads the
    /// search icon (what `debug.omnibar`'s `chip` reports).
    @Test func theBarDrawsNoChipLabelOnANewTab() throws {
        let bar = AddressBarView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        window.contentView!.addSubview(bar)
        bar.update(url: URL(string: "chrome://settings/"), security: .local)
        #expect(bar.debugSnapshot.chipLabel == PageInfoStrings.product, "an internal page keeps its chip")
        for address in Self.newTabAddresses {
            bar.update(url: URL(string: address), security: .none)
            #expect(bar.debugSnapshot.chipLabel == nil, "\(address)")
            #expect(bar.debugSnapshot.chipSymbol == PageInfoIndicator.searchSymbol, "\(address)")
            bar.update(url: URL(string: "chrome://settings/"), security: .local)
        }
    }

    /// The other internal pages keep the chip: the fix is the New Tab rule, not a hidden chip.
    @Test func otherInternalPagesKeepTheProductChip() throws {
        for address in ["chrome://settings/", "chrome://extensions/", "about:version", "cmux://settings"] {
            let state = OmnibarState(pageURL: try #require(URL(string: address)))
            let indicator = PageInfoIndicator.omnibar(state, security: .local)
            #expect(indicator.label == .product, "\(address)")
            #expect(indicator.symbol == PageInfoIndicator.productSymbol, "\(address)")
        }
    }
}
