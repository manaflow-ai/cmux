import AppKit
import CmuxNextActions
@testable import CmuxNextApp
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
        #expect(egress + 1 == annotate)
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
        let shown = BrowserEgressSwitch(choice: .cloud, leavesFromCloud: true, machineName: "Cloud")
        // Each row runs the registered action (the menu-rows guard), on its tab, with the choice as its argument.
        let registry = ActionRegistry(catalog: ActionCatalog.all.filter { $0.id == "browser.cloudEgress" })
        var ran: [(tab: String?, choice: String?)] = []
        registry.bind("browser.cloudEgress", invoke: { ran.append(($0.target?.id, $0["choice"]?.stringValue)) })
        bar.egressMenu = { AppServices.egressMenu(shown, tab: "browser-1", registry: registry) }
        #expect(bar.egressButton.choicesMenu() == nil, "no menu while the switch is hidden")
        bar.setEgressSwitch(shown)
        let menu = try #require(bar.egressButton.choicesMenu())
        #expect(menu.items.map(\.title) == ["Automatic: localhost from Cloud", "Every Site from Cloud", "Every Site from This Mac"])
        #expect(menu.items.map(\.state) == [.off, .on, .off])
        #expect(menu.items.allSatisfy { $0.identifier?.rawValue == "cmux.action.browser.cloudEgress" })
        menu.performActionForItem(at: 0)
        #expect(ran.map(\.tab) == ["browser-1"])
        #expect(ran.map(\.choice) == ["automatic"])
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
