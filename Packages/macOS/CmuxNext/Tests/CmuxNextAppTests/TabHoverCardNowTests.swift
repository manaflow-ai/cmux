import AppKit
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextResources
@testable import CmuxNextTabs
import Foundation
import Testing

/// CMUX-2256: a tab's hover card says one line of what matters now, the first that applies (the page is not
/// responding, it plays sound), and has one button only for what a click on the tab would not do: Reload for a page
/// not responding, Sleep for a heavy page in the background.
@MainActor
struct TabHoverCardNowTests {
    private func page() -> TabItem {
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 7), kind: .browser, title: "cmux docs",
                                       url: "https://cmux.com/docs", browserEngine: "cef"))
        return TabItemMapping.shared.item(tab, fallbackTitle: "New Tab")
    }

    private func report(_ item: TabItem, gigabytes: UInt64) -> ResourceReport {
        let usage = ResourceUsage(cpu: 0.01, memoryBytes: gigabytes << 30)
        return ResourceReport(tabs: [TabResourceReport(id: item.id.rawValue, title: "", kind: .chromium, usage: usage,
                                                       processCount: 1, sharedWithTabs: 0, available: true)],
                              total: usage, processCount: 1)
    }

    @Test func aPageNotRespondingSaysSoFirstAndOffersReload() {
        var item = page()
        item.hover.unresponsive = true
        item.audio = .playing
        let lines = TabHoverCardLines.make(item, report: report(item, gigabytes: 2), now: Date())
        #expect(lines.now == Strings.hoverNotResponding)
        #expect(lines.rows.first == Strings.hoverNotResponding)
        #expect(lines.action == .reload)
        #expect(TabHoverAction.reload.actionID == "reloadTab")

        let card = TabHoverCardView()
        card.configure(.tab(item))
        #expect(card.reportedLines.dropFirst().first == Strings.hoverNotResponding)
        #expect(!card.actionButton.isHidden)
        #expect(card.actionButton.title == Strings.hoverReload)
    }

    @Test func aPagePlayingSaysSoWithNoButton() {
        var item = page()
        item.audio = .playing
        let lines = TabHoverCardLines.make(item, report: nil, now: Date())
        #expect(lines.now == Strings.hoverPlaying)
        #expect(lines.action == nil)
        item.audio = .muted
        #expect(TabHoverCardLines.make(item, report: nil, now: Date()).now == nil)
    }

    @Test func aHeavyPageInTheBackgroundOffersSleepAndTheShownOneDoesNot() {
        let item = page()
        #expect(TabHoverCardLines.make(item, report: report(item, gigabytes: 2), now: Date()).action == .sleep)
        #expect(TabHoverCardLines.make(item, report: report(item, gigabytes: 2), now: Date(), selected: true).action == nil)
        #expect(TabHoverCardLines.make(item, report: report(item, gigabytes: 0), now: Date()).action == nil)
        #expect(TabHoverAction.sleep.actionID == "hibernateTab")
        var dormant = item
        dormant.isDormant = true
        #expect(TabHoverCardLines.make(dormant, report: report(item, gigabytes: 2), now: Date()).action == nil)
    }

    @Test func theButtonSendsItsActionForTheTab() {
        let card = TabHoverCardView()
        var item = page()
        item.hover.unresponsive = true
        card.configure(.tab(item))
        var sent: TabHoverAction?
        card.actionButton.onAction = { sent = $0 }
        card.actionButton.performClick(nil)
        #expect(sent == .reload)
        #expect(TabStripIntent.runTabAction("reloadTab", item.id).tabAction == "reloadTab")
    }

    /// CMUX-2267: an AI chat site answering shows the working mark and says "Answering"; an answer that ended while
    /// the page was hidden shows the unread dot. A mark the tab already shows stays.
    @Test func aChatSiteAnsweringShowsTheWorkingMarkAndAnUnseenAnswerTheDot() {
        var item = page()
        item.applyPage(audio: nil, unresponsive: false, answering: true, answeredUnseen: false)
        #expect(item.indicator == .working(progress: nil))
        #expect(TabHoverCardLines.make(item, report: nil, now: Date()).now == Strings.hoverAnswering)
        var ended = page()
        ended.applyPage(audio: .playing, unresponsive: false, answering: false, answeredUnseen: true)
        #expect(ended.isUnread && ended.indicator == .idle && ended.audio == .playing)
        #expect(TabHoverCardLines.make(ended, report: nil, now: Date()).now == Strings.hoverPlaying)
        var loading = page()
        loading.indicator = .busy
        loading.applyPage(audio: nil, unresponsive: false, answering: true, answeredUnseen: false)
        #expect(loading.indicator == .busy, "the page's own spinner stays")
    }
}
