import CmuxNextBrowser
import CmuxNextBrowserCore
import CmuxNextBrowserTabs
import CmuxNextDaemon
import CmuxNextSettings
import Foundation
import Testing
import WebKit

/// T5: a Chromium tab whose protected media fails moves to WebKit in the same tab: the daemon moves
/// the record first, then the page is swapped; nothing is opened beside it. A refused record move
/// opens a WebKit tab after it instead, and a tab moves once.
@MainActor
struct BrowserDRMFallbackMoverTests {
    final class Host: BrowserDRMFallbackHost {
        var pinned = false, moved = false, offTheRecord = false, inPlace = true, recordMoves = true
        var steps: [String] = []
        var learned: [String] = []
        var shown: (any BrowserTab)?
        var key = "tab1"
        var remakeDuringCookies = false

        func make(_ mode: BrowserDRMFallback) -> BrowserDRMFallbackMover { BrowserDRMFallbackMover(mode: { mode }) { [unowned self] in self } }

        func drmTabKey(of page: any BrowserTab) -> String? { shown = shown ?? page; return key }
        func drmShown(_ key: String) -> Bool { true }
        func drmEnginePinned(_ key: String) -> Bool { pinned }
        func drmMoved(_ key: String) -> Bool { moved }
        func drmNoteMoved(_ key: String) { steps.append("noted"); moved = true }
        func drmOffTheRecord(_ key: String, profile: BrowserProfileID) -> Bool { offTheRecord }
        func drmMovesInPlace(_ key: String) -> Bool { inPlace }
        func drmMoveRecord(_ key: String) async -> Bool { steps.append("record"); return recordMoves }
        var drmRules: any BrowserSiteEngineMatching { BrowserSiteEngines.fallback }
        func drmLearn(_ host: String) async throws {
            let read = learned  // a read-modify-write, as the settings write is
            await Task.yield()
            learned = read + [host]
        }
        func drmCookieStore(_ profile: BrowserProfileID) -> WKHTTPCookieStore? {
            if remakeDuringCookies { shown = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration()) }
            return nil
        }
        func drmWebKitPage(id: BrowserTabID, profile: BrowserProfileID, url: URL, zoom: Double) -> any BrowserTab {
            steps.append("webkit \(url.host() ?? "") same-id \(id == shown?.id)")
            return MockBrowserEngine(kind: .webkit).makeMockTab(BrowserTabConfiguration(id: id, initialURL: url))
        }
        func drmShows(_ page: any BrowserTab, in key: String) -> Bool { shown === page }
        func drmSwap(_ key: String, to page: any BrowserTab) { steps.append("swap \(page.engineKind == .webkit ? "webkit" : "cef")"); shown = page }
        func drmNotice(_ notice: CmuxNextBrowserCore.BrowserProtectedMedia.Notice, in key: String) { steps.append(notice == .learned ? "note learned" : "note") }
        func drmReopen(_ key: String, url: URL, background: Bool, notice: CmuxNextBrowserCore.BrowserProtectedMedia.Notice) { steps.append("reopen \(url.host() ?? "") \(background)"); moved = true }
    }

    private static func page(_ address: String) -> MockBrowserTab {
        let page = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: address)))
        page.load(URL(string: address)!)
        return page
    }

    private let licence = BrowserProtectedMedia(keySystem: "com.widevine.alpha", reason: "license-http-403")

    @Test func aLicenceFailureSwapsTheSameTabAfterTheRecordMovesAndLearnsTheSite() async {
        let host = Host(), mover = host.make(.learned)
        let page = Self.page("https://listen.tidal.com/album/1")
        let failed = mover.failed(page, licence)
        #expect(failed?.move.swaps == true)
        await failed?.work.value
        #expect(host.steps == ["noted", "record", "webkit listen.tidal.com same-id true", "swap webkit", "note learned"])
        #expect(host.learned == ["listen.tidal.com"])
        #expect(mover.failed(page, licence)?.move.swaps == false)  // once per tab
        #expect(host.steps.count == 5)
    }

    /// A second failure while the first move is under way starts nothing.
    @Test func aTabMovesOnceWhileItsMoveIsUnderWay() async {
        let host = Host(), mover = host.make(.learned)
        let page = Self.page("https://listen.tidal.com/")
        let first = mover.move(page, to: URL(string: "https://listen.tidal.com/")!, background: false, notice: .reopened)
        #expect(mover.move(page, to: URL(string: "https://listen.tidal.com/")!, background: false, notice: .reopened) == nil)
        await first?.value
        #expect(host.steps.filter { $0 == "record" }.count == 1)
    }

    @Test func aRefusedRecordMoveOpensAWebKitTabInstead() async {
        let host = Host(), mover = host.make(.learned)
        host.recordMoves = false
        let task = mover.move(Self.page("https://open.spotify.com/album/1"), to: URL(string: "https://open.spotify.com/album/1")!,
                              background: false, notice: .reopened)
        await task?.value
        #expect(host.steps == ["noted", "record", "reopen open.spotify.com false"])
    }

    @Test func aDaemonThatCannotMoveEnginesOrTheOffFallbackOpensANewTab() {
        let host = Host()
        host.inPlace = false
        #expect(host.make(.learned).move(Self.page("https://open.spotify.com/"), to: URL(string: "https://open.spotify.com/")!,
                                         background: true, notice: .reopened) == nil)
        #expect(host.steps == ["reopen open.spotify.com true"])
        let off = Host()
        _ = off.make(.off).failed(Self.page("https://open.spotify.com/"), BrowserProtectedMedia(keySystem: "com.widevine.alpha"))
        #expect(off.steps == ["reopen open.spotify.com false"])
        #expect(off.learned.isEmpty)
    }

    /// Two tabs that fail at once both land in the learned list: the writes go one after the other.
    @Test func twoFailuresAtOnceAreBothLearned() async {
        let host = Host(), mover = host.make(.learned)
        host.inPlace = false
        let first = mover.failed(Self.page("https://listen.tidal.com/"), licence)
        host.moved = false
        let second = mover.failed(Self.page("https://app.roku.com/watch/1"), licence)
        await first?.work.value
        await second?.work.value
        #expect(host.learned == ["listen.tidal.com", "app.roku.com"])
    }

    /// A page re-made while the cookies were copied keeps its record: nothing moves under it, and the tab is not marked moved.
    @Test func aPageRemadeBeforeTheRecordMovesLeavesTheRecord() async {
        let host = Host(), mover = host.make(.learned)
        host.remakeDuringCookies = true
        await mover.failed(Self.page("https://listen.tidal.com/"), licence)?.work.value
        #expect(host.steps.isEmpty)
        #expect(!host.moved)  // its re-made page may still move
    }

    /// A stand-in (a tab with no daemon record yet) is not moved: its daemon tab is, once it has one.
    @Test func aStandInIsNotMoved() {
        let host = Host(), mover = host.make(.learned)
        host.key = ProvisionalTab.idPrefix + "1"
        #expect(mover.failed(Self.page("https://listen.tidal.com/"), licence) == nil)
        #expect(host.steps.isEmpty && !host.moved)
    }

    @Test func aLicenceFailureWithTheFallbackOffChangesNothing() {
        let host = Host()
        _ = host.make(.off).failed(Self.page("https://listen.tidal.com/"), licence)
        _ = host.make(.knownSites).failed(Self.page("https://listen.tidal.com/"), licence)
        #expect(host.steps.isEmpty)
        #expect(host.learned.isEmpty)
    }
}
