import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// An internal page's omnibar shows the same leading icon a web page does and no ">_ cmux" text chip
/// (https://github.com/manaflow-ai/cmux/issues/73312: chrome://extensions drew ">_ cmux" before its address, google.com
/// only the page info icon). Every internal scheme: chrome://, cef://, about:, cmux://, view-source:, devtools:, and the
/// New Tab addresses.
@MainActor
@Suite(.closesItsWindows)
struct OmnibarInternalPageIconTests {
    nonisolated static let internalAddresses: [String] = [
        "chrome://extensions",
        "chrome://settings/",
        "chrome://version",
        "cef://about",
        "about:version",
        "cmux://history",
        "cmux://settings",
        "view-source:https://www.google.com/",
        "devtools://devtools/bundled/inspector.html",
    ]

    nonisolated static let newTabAddresses: [String] = [BrowserNewTabPage.chromiumURL, "chrome://newtab", "about:blank"]

    private static let web = PageInfoIndicator.resolve(
        site: PageInfoSite(url: URL(string: "https://google.com/"), security: .secure), isFocused: false, editingSymbol: nil)

    @Test(arguments: internalAddresses)
    func internalPageShowsTheWebPageIcon(_ address: String) throws {
        let site = PageInfoSite(url: try #require(URL(string: address)), security: .none)
        for isFocused in [false, true] {
            let indicator = PageInfoIndicator.resolve(site: site, isFocused: isFocused, editingSymbol: nil)
            #expect(indicator.symbol == Self.web.symbol, "\(address) focused \(isFocused): \(indicator.symbol)")
            #expect(indicator.label == nil, "\(address) focused \(isFocused): label \(String(describing: indicator.label))")
            #expect(indicator.tone == .neutral)
            #expect(indicator.isTriggerable, "\(address): the icon still opens page info")
        }
    }

    /// A New Tab's field is empty: Chrome's search icon, no text, and no page info to open.
    @Test(arguments: newTabAddresses)
    func newTabShowsTheSearchIconAlone(_ address: String) throws {
        let site = PageInfoSite(url: try #require(URL(string: address)), security: .none)
        for isFocused in [false, true] {
            let indicator = PageInfoIndicator.resolve(site: site, isFocused: isFocused, editingSymbol: nil)
            #expect(indicator.symbol == PageInfoIndicator.searchSymbol, "\(address) focused \(isFocused): \(indicator.symbol)")
            #expect(indicator.label == nil, "\(address) focused \(isFocused): label \(String(describing: indicator.label))")
            #expect(!indicator.isTriggerable, "\(address): an empty field opens no page info")
        }
    }

    /// The drawn bar: the chip is icon-only, as wide as google.com's, with no visible text.
    @Test(arguments: internalAddresses + newTabAddresses)
    func barDrawsIconOnly(_ address: String) throws {
        let bar = AddressBarView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 80), styleMask: [.titled],
                              backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        window.contentView!.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 10),
            bar.widthAnchor.constraint(equalToConstant: 840),
            bar.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 20),
        ])
        bar.update(url: try #require(URL(string: "https://google.com/")), security: .secure)
        window.contentView!.layoutSubtreeIfNeeded()
        let webWidth = bar.chip.intrinsicContentSize.width

        bar.update(url: try #require(URL(string: address)), security: .none)
        window.contentView!.layoutSubtreeIfNeeded()
        let shownText = bar.chip.subviews.compactMap { $0 as? ChromeLabel }.filter { !$0.isHidden }.map(\.stringValue)
        #expect(shownText.allSatisfy { $0.isEmpty }, "\(address): chip text \(shownText)")
        #expect(bar.chip.indicator.label == nil)
        #expect(bar.chip.intrinsicContentSize.width == webWidth, "\(address): chip as wide as a web page's icon")
    }
}
