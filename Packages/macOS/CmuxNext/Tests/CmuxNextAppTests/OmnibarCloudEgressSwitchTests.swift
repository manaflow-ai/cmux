import AppKit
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
        var chosen: [BrowserEgressSwitch.Choice] = []
        bar.onEgressChoice = { chosen.append($0) }
        bar.setEgressSwitch(BrowserEgressSwitch(choice: .cloud, leavesFromCloud: true, machineName: "Cloud"))
        let menu = try #require(bar.egressButton.choicesMenu())
        #expect(menu.items.map(\.title) == ["Automatic: localhost from Cloud", "Every Site from Cloud", "Every Site from This Mac"])
        #expect(menu.items.map(\.state) == [.off, .on, .off])
        menu.performActionForItem(at: 0)
        #expect(chosen == [.automatic])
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

    @Test func togglingEgressAndRebindingPreservesAnnotateAndBookmarkIcons() async throws {
        let url = try #require(URL(string: "https://example.com/"))
        let (chrome, window) = chrome(url: url.absoluteString)
        defer { window.close() }
        let bar = chrome.addressBar
        var choice = BrowserEgressSwitch.Choice.cloud
        func makeState() -> BrowserChromeTabState {
            let state = BrowserChromeTabState()
            state.egressSwitch = { pageURL in
                BrowserEgressSwitch(
                    choice: choice,
                    leavesFromCloud: choice == .cloud || (choice == .automatic && pageURL?.host() == "localhost"),
                    machineName: "Cloud"
                )
            }
            state.onPageURLChange = { pageURL in
                let canBookmark = pageURL.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") } ?? false
                state.bookmarkStar = canBookmark ? .off : .hidden
            }
            return state
        }

        let oldTab = chrome.tab
        let oldState = makeState()
        oldState.bookmarkStar = .off
        chrome.bind(oldTab, state: oldState)
        #expect(!bar.egressButton.isHidden && bar.egressButton.shownIcon == .cloud)
        #expect(!bar.annotateButton.isHidden)
        #expect(!bar.starButton.isHidden)

        // Simulate store recreate (swapPage / reroute): retiring the old entry releases chrome to a blank tab
        // before binding the replacement tab whose Chromium page starts blank/about:blank while waking.
        choice = .local
        let waking = try #require(oldState.wakingState(for: oldTab.state, target: url))
        BrowserTabRetirement(tab: oldTab, state: oldState).retire()
        let replacement = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: nil))
        let newState = makeState()
        newState.holdAddress(whileWaking: waking)
        chrome.bind(replacement, state: newState)

        #expect(!bar.egressButton.isHidden && bar.egressButton.shownIcon == .machineLocal)
        #expect(!bar.annotateButton.isHidden, "Annotate Page must stay visible after egress toggle rebind")
        #expect(!bar.starButton.isHidden, "Bookmark star must stay visible after egress toggle rebind")
        #expect(bar.displayedText == "example.com")

        // A transient about:blank while the recreated page boots keeps the held URL and all three icons.
        replacement.load(try #require(URL(string: "about:blank")))
        for _ in 0..<8 { await Task.yield() }
        #expect(!bar.egressButton.isHidden && bar.egressButton.shownIcon == .machineLocal)
        #expect(!bar.annotateButton.isHidden)
        #expect(!bar.starButton.isHidden)
        #expect(bar.displayedText == "example.com")

        // Once the recreated page commits the real URL, the waking hold clears and all three icons stay shown.
        replacement.load(url)
        for _ in 0..<8 { await Task.yield() }
        #expect(chrome.wakingAddress == nil)
        #expect(!bar.egressButton.isHidden && bar.egressButton.shownIcon == .machineLocal)
        #expect(!bar.annotateButton.isHidden)
        #expect(!bar.starButton.isHidden)
    }

    @Test func switchingFromBlankTabToLoadedTabRestoresAnnotateAndBookmarkIcons() throws {
        let (chrome, window) = chrome(url: "https://example.com/")
        defer { window.close() }
        let bar = chrome.addressBar
        let engine = MockBrowserEngine(kind: .cef)
        let blankTab = engine.makeMockTab(BrowserTabConfiguration(initialURL: nil))
        let loadedTab = engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))

        let blankState = BrowserChromeTabState()
        blankState.egressSwitch = { _ in BrowserEgressSwitch(choice: .cloud, leavesFromCloud: true, machineName: "Cloud") }
        let loadedState = BrowserChromeTabState()
        loadedState.egressSwitch = { _ in BrowserEgressSwitch(choice: .cloud, leavesFromCloud: true, machineName: "Cloud") }
        loadedState.bookmarkStar = .off

        chrome.bind(blankTab, state: blankState)
        #expect(!bar.egressButton.isHidden)
        #expect(bar.annotateButton.isHidden)
        #expect(bar.starButton.isHidden)

        chrome.bind(loadedTab, state: loadedState)
        #expect(!bar.egressButton.isHidden)
        #expect(!bar.annotateButton.isHidden, "Annotate Page must show for the incoming loaded tab, not stay hidden from the leaving blank tab")
        #expect(!bar.starButton.isHidden)
    }
}
