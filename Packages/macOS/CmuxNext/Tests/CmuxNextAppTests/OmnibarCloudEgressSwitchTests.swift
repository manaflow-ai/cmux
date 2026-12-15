import AppKit
import CmuxNextActions
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import CmuxNextIcons
import CmuxNextTestSupport
import Testing

/// The Cloud browser's egress switch in the omnibar (https://github.com/manaflow-ai/cmux/issues/76303): right before
/// Annotate Page, the cloud while the page loads from the Cloud machine and the Mac while it loads from this Mac; a
/// click sends every site the other way, its menu offers all three choices, and a tab that is not a Cloud browser's
/// shows none.
@MainActor @Suite(.serialized, .closesItsWindows) struct OmnibarCloudEgressSwitchTests {
    private func chrome(url: String) -> (BrowserChromeView, NSWindow) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: url)))
        let chrome = BrowserChromeView(tab: tab)
        chrome.frame = NSRect(x: 0, y: 0, width: 1200, height: 500)
        window.contentView = chrome
        chrome.layoutSubtreeIfNeeded()
        return (chrome, window)
    }

    @Test func showsBeforeAnnotatePageWithTheSideThePageLoadsFrom() throws {
        let (chrome, window) = chrome(url: "http://localhost:3000/")
        defer { window.close() }
        let bar = chrome.addressBar
        bar.setAnnotatePage(available: true, on: false)
        bar.setEgressSwitch(BrowserEgressSwitch(choice: .automatic, leavesFromCloud: true, machineName: "Cloud"))
        #expect(!bar.egressButton.isHidden)
        let order = bar.badges.arrangedSubviews
        let egress = try #require(order.firstIndex { $0 === bar.egressButton })
        let annotate = try #require(order.firstIndex { $0 === bar.annotateButton })
        // Only hidden badges may sit between the egress switch and Annotate Page. The zoom badge appears at a
        // non-default zoom level but does not change the visible order.
        let between = order.dropFirst(egress + 1).prefix(max(0, annotate - egress - 1))
        #expect(egress < annotate && between.allSatisfy(\.isHidden),
                "\(between.filter { !$0.isHidden }) between the egress switch (\(egress)) and Annotate Page (\(annotate))")
        #expect(AnnotatePageButton.spacing(after: bar.egressButton, in: bar.badges) == AnnotatePageButton.starSpacing)
        #expect(bar.egressButton.shownIcon == .cloud)
        #expect(bar.egressButton.accessibilityLabel() == "Loads from Cloud")

        bar.setEgressSwitch(BrowserEgressSwitch(choice: .automatic, leavesFromCloud: false, machineName: "Cloud"))
        #expect(bar.egressButton.shownIcon == .machineLocal)
        #expect(bar.egressButton.accessibilityLabel() == "Loads from This Mac")

        bar.setEgressSwitch(nil)
        #expect(bar.egressButton.isHidden)
        #expect(bar.egressSwitch == nil)
    }

    @Test func aClickSendsEverySiteTheOtherWay() {
        let (chrome, window) = chrome(url: "http://localhost:3000/")
        defer { window.close() }
        let bar = chrome.addressBar
        var chosen: [BrowserEgressSwitch.Choice] = []
        bar.onEgressChoice = { chosen.append($0) }
        bar.setEgressSwitch(BrowserEgressSwitch(choice: .automatic, leavesFromCloud: true, machineName: "Cloud"))
        bar.egressButton.press()
        bar.setEgressSwitch(BrowserEgressSwitch(choice: .local, leavesFromCloud: false, machineName: "Cloud"))
        #expect(bar.egressButton.accessibilityPerformPress())
        #expect(chosen == [.local, .cloud])
    }

    @Test func itsMenuOffersEveryChoiceWithTheCurrentOneChecked() throws {
        let (chrome, window) = chrome(url: "https://example.com/")
        defer { window.close() }
        let bar = chrome.addressBar
        var chosen: [BrowserEgressSwitch.Choice] = []
        bar.onEgressChoice = { chosen.append($0) }
        bar.setEgressSwitch(BrowserEgressSwitch(choice: .cloud, leavesFromCloud: true, machineName: "Cloud"))
        let menu = try #require(bar.egressButton.choicesMenu())
        #expect(menu.items.map(\.title) == ["Automatic: localhost from Cloud", "Every Site from Cloud", "Every Site from This Mac"])
        #expect(menu.items.map(\.state) == [.off, .on, .off])
        // Each row runs its choice's action (check-menu-actions.py), not a selector of its own.
        #expect(menu.items.map { ActionRegistry.menuRun(of: $0)?.id.rawValue } == ["browser.egress.automatic", "browser.egress.cloud", "browser.egress.local"])
        menu.performActionForItem(at: 0)
        menu.performActionForItem(at: 2)
        #expect(chosen == [.automatic, .local])
    }

    /// cmux#76980: an SSH host is a computer like this Mac, in the switch and in its menu; a Cloud machine keeps the cloud.
    @Test func anSSHHostDrawsAComputerNotTheCloud() throws {
        let (chrome, window) = chrome(url: "https://example.com/")
        defer { window.close() }
        let bar = chrome.addressBar
        bar.setEgressSwitch(BrowserEgressSwitch(choice: .cloud, leavesFromCloud: true, machineName: "macbook-pro-171", machineIsCloud: false))
        #expect(bar.egressButton.shownIcon == .machineRemote)
        let menu = try #require(bar.egressButton.choicesMenu())
        #expect(menu.items.map(\.title) == ["Automatic: localhost from macbook-pro-171", "Every Site from macbook-pro-171", "Every Site from This Mac"])
        #expect(menu.items.map { $0.image != nil } == [false, true, true])
        bar.setEgressSwitch(BrowserEgressSwitch(choice: .local, leavesFromCloud: false, machineName: "macbook-pro-171", machineIsCloud: false))
        #expect(bar.egressButton.shownIcon == .machineLocal)
        bar.setEgressSwitch(BrowserEgressSwitch(choice: .cloud, leavesFromCloud: true, machineName: "Cloud"))
        #expect(bar.egressButton.shownIcon == .cloud)
    }

    @Test func theTabStateDrivesTheSwitchForEachPage() {
        let (chrome, window) = chrome(url: "http://localhost:3000/")
        defer { window.close() }
        let state = BrowserChromeTabState()
        var choice = BrowserEgressSwitch.Choice.automatic
        state.egressSwitch = { url in
            BrowserEgressSwitch(choice: choice, leavesFromCloud: choice == .cloud || (choice == .automatic && url?.host() == "localhost"),
                                machineName: "Cloud")
        }
        chrome.bind(chrome.tab, state: state)
        #expect(chrome.addressBar.egressSwitch?.leavesFromCloud == true)
        choice = .local
        state.refreshEgressSwitch()
        #expect(chrome.addressBar.egressSwitch?.leavesFromCloud == false)
        #expect(chrome.addressBar.egressSwitch?.choice == .local)
        state.egressSwitch = nil
        #expect(chrome.addressBar.egressButton.isHidden)
    }
}
