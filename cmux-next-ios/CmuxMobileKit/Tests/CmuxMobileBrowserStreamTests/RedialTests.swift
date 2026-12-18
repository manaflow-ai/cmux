import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileBrowserStream

/// transport-verify-20261019.md defect 7: after a redial (transport switch,
/// cmux-mobile-host restart) only the shown tab opens again, tabs the Mac no longer
/// lists are dropped, the shown tab tells the Mac it is shown (so it takes
/// the media lane back), and a page the Mac stopped comes back instead of
/// freezing.
final class FakeOpener: BrowserStreamOpening, @unchecked Sendable {
    let lock = NSLock()
    private(set) var opens: [(tab: String, url: String?)] = []
    private var sinks: [String: any BrowserStreamSink] = [:]
    private var streams: [String: FakeStream] = [:]

    func openBrowser(tab: String, url: String?, sink: any BrowserStreamSink) async throws -> any BrowserStreamConnection {
        let stream = FakeStream()
        lock.withLock {
            opens.append((tab, url))
            sinks[tab] = sink
            streams[tab] = stream
        }
        return stream
    }

    var tabs: [String] { lock.withLock { opens.map(\.tab) } }
    func sink(_ tab: String) -> (any BrowserStreamSink)? { lock.withLock { sinks[tab] } }
    func stream(_ tab: String) -> FakeStream? { lock.withLock { streams[tab] } }
}

@MainActor @Suite(.timeLimit(.minutes(2))) struct RedialTests {
    func settle() async { for _ in 0..<40 { await Task.yield() } }

    func until(_ check: () -> Bool) async {
        for _ in 0..<200 where !check() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// A tab shown and laid out, its stream welcomed.
    func show(_ model: StreamedBrowserModel, on opener: FakeOpener) async {
        model.setVisible(true)
        model.layout(points: CGSize(width: 402, height: 700), screenScale: 3)
        model.reconnect()
        await until { opener.sink(model.tab) != nil }
        opener.sink(model.tab)?.browserMessage(Data(#"{"t":"welcome","caps":[]}"#.utf8))
        await settle()
    }

    func dropLink(_ opener: FakeOpener, _ tabs: [String]) async {
        for tab in tabs { opener.sink(tab)?.browserClosed(code: "link_closed", reason: "") }
        await settle()
    }

    @Test func onlyTheShownTabOpensAgainOnANewLink() async throws {
        let directory = StreamedBrowserDirectory()
        let first = FakeOpener()
        directory.opener = { first }
        let a = try #require(directory.model(tab: "s1", url: URL(string: "https://example.com/a")))
        let b = try #require(directory.model(tab: "s2", url: URL(string: "https://example.com/b")))
        await show(a, on: first)
        a.setVisible(false)
        await show(b, on: first)
        #expect(first.tabs == ["s1", "s2"])
        first.sink("s2")?.browserMessage(Data(#"{"t":"rb.page","url":"https://example.org/moved","title":"M","loading":false,"can_go_back":true,"can_go_forward":false}"#.utf8))
        await settle()
        await dropLink(first, ["s1", "s2"])

        let second = FakeOpener()
        directory.opener = { second }
        directory.linkChanged()
        await until { !second.tabs.isEmpty }
        await settle()
        #expect(second.tabs == ["s2"], "only the shown tab opens on the new link")
        // A restarted cmux-mobile-host starts the page where it was.
        #expect(second.lock.withLock { second.opens.first?.url } == "https://example.org/moved")

        // The hidden one opens when it is shown again.
        b.setVisible(false)
        a.setVisible(true)
        await until { second.tabs.count == 2 }
        #expect(second.tabs == ["s2", "s1"])
    }

    /// A redial that wins over the link kept beside it (2026-12-12, the Mac silent for 6 s):
    /// the new link is up before the old one closes, so the page hears of the new link while
    /// its stream is still open and of the old link's close after. It opens on the new link
    /// then; it waited for a link that had already come, on a frozen frame, until the next
    /// redial (phone rows: link up 10:30:49.875, link down 49.883, stream closed 49.945).
    @Test func droppingAMacPageDoesNotDropAnUnownedPendingPage() async throws {
        let directory = StreamedBrowserDirectory()
        let focused = FakeOpener()
        directory.opener = { focused }
        directory.macOpener = { _ in focused }
        let pending = try #require(directory.model(tab: "s1", url: nil))
        let owned = try #require(directory.model(tab: "s1", url: nil, macID: "mac-a"))

        directory.drop(tab: "s1", macID: "mac-a")

        #expect(directory.model(tab: "s1", url: nil) === pending,
                "a Mac-specific close must not discard the unowned pending page")
        #expect(directory.model(tab: "s1", url: nil, macID: "mac-a") !== owned)
    }

    @Test func aSecondaryMacReconnectDoesNotWakeAnUnownedPage() async throws {
        let directory = StreamedBrowserDirectory()
        let focused = FakeOpener()
        directory.opener = { focused }
        let page = try #require(directory.model(tab: "s1", url: nil))
        await show(page, on: focused)

        await dropLink(focused, ["s1"])
        directory.linkChanged(macID: "secondary-mac")
        await settle()

        #expect(focused.tabs == ["s1"], "a Mac-specific reconnect must not reopen an unowned page")
    }

    @Test func aStreamThatClosesAfterTheNewLinkIsUpOpensOnIt() async throws {
        let directory = StreamedBrowserDirectory()
        let first = FakeOpener()
        directory.opener = { first }
        let a = try #require(directory.model(tab: "s1", url: URL(string: "https://example.com/a")))
        await show(a, on: first)

        let second = FakeOpener()
        directory.opener = { second }
        directory.linkChanged()
        await settle()
        #expect(second.tabs.isEmpty, "the stream on the old link is still open")
        await dropLink(first, ["s1"])
        await until { !second.tabs.isEmpty }
        #expect(second.tabs == ["s1"], "the page opens on the link that is already up")

        // A link that only dropped still waits for the next one.
        await dropLink(second, ["s1"])
        let third = FakeOpener()
        directory.opener = { third }
        await settle()
        #expect(third.tabs.isEmpty)
        directory.linkChanged()
        await until { !third.tabs.isEmpty }
        #expect(third.tabs == ["s1"])
    }

    /// A hidden page whose stream closes after the new link is up stays closed until shown.
    @Test func aHiddenStreamThatClosesAfterTheNewLinkIsUpWaitsToBeShown() async throws {
        let directory = StreamedBrowserDirectory()
        let first = FakeOpener()
        directory.opener = { first }
        let a = try #require(directory.model(tab: "s1", url: nil))
        await show(a, on: first)
        a.setVisible(false)
        let second = FakeOpener()
        directory.opener = { second }
        directory.linkChanged()
        await dropLink(first, ["s1"])
        #expect(second.tabs.isEmpty)
        a.setVisible(true)
        await until { !second.tabs.isEmpty }
        #expect(second.tabs == ["s1"])
    }

    /// A link that came up while the app was in the background opens the
    /// shown tab when the app comes back.
    @Test func theShownTabOpensWhenTheAppComesBack() async throws {
        let directory = StreamedBrowserDirectory()
        let first = FakeOpener()
        directory.opener = { first }
        let a = try #require(directory.model(tab: "s1", url: nil))
        await show(a, on: first)
        directory.setAppActive(false)
        await dropLink(first, ["s1"])
        let second = FakeOpener()
        directory.opener = { second }
        directory.linkChanged()
        await settle()
        #expect(second.tabs.isEmpty)
        directory.setAppActive(true)
        await until { second.tabs == ["s1"] }
        #expect(second.tabs == ["s1"])
    }

    /// Live check (switch row): a browser workspace made on the phone opens
    /// its page under the placeholder tab id; the Mac's real tab id must take
    /// it over, or the redial reopens a new blank host for the real id.
    @Test func droppingOneMacKeepsTheOtherMacsFrozenFrame() async throws {
        let directory = StreamedBrowserDirectory()
        let macA = FakeOpener()
        let macB = FakeOpener()
        directory.macOpener = { id in id == "mac-a" ? macA : macB }
        let a = try #require(directory.model(tab: "s1", url: nil, macID: "mac-a"))
        let b = try #require(directory.model(tab: "s1", url: nil, macID: "mac-b"))
        await show(a, on: macA)
        await show(b, on: macB)

        let units = try DecoderTests.encode(frames: 1, width: 32, height: 32)
        for (opener, model) in [(macA, a), (macB, b)] {
            opener.sink("s1")?.browserFrame(BrowserStreamFrame(stream: 0, frame: 0, keyframe: true,
                                                                  accessUnit: units[0], captureMicros: 0,
                                                                  receivedMicros: 0, ageMicros: nil))
            await until { model.meter.frames == 1 }
            model.setVisible(false)
            model.takeSnapshot()
            await until { model.snapshot != nil }
        }
        directory.reset()
        directory.drop(tab: "s1", macID: "mac-a")

        let restored = try #require(directory.model(tab: "s1", url: nil, macID: "mac-b"))
        #expect(restored.snapshot != nil, "dropping Mac A must not discard Mac B's retained frame")
    }

    /// A placeholder can be reset while it is hidden, leaving only its frozen frame.
    /// When the Mac later gives it a real surface id, that frame must follow the page.
    @Test func renamingAResetPlaceholderPreservesItsFrozenFrame() async throws {
        let directory = StreamedBrowserDirectory()
        let mac = FakeOpener()
        directory.macOpener = { _ in mac }
        let page = try #require(directory.model(tab: "new-same", url: nil, macID: "mac-a"))
        await show(page, on: mac)

        let units = try DecoderTests.encode(frames: 1, width: 32, height: 32)
        mac.sink("new-same")?.browserFrame(BrowserStreamFrame(stream: 0, frame: 0, keyframe: true,
                                                                accessUnit: units[0], captureMicros: 0,
                                                                receivedMicros: 0, ageMicros: nil))
        await until { page.meter.frames == 1 }
        page.setVisible(false)
        page.takeSnapshot()
        await until { page.snapshot != nil }
        #expect(page.snapshot != nil, "the placeholder has a frozen frame before reset")

        directory.reset()
        directory.rename(tab: "new-same", to: "s108", macID: "mac-a")

        let restored = try #require(directory.model(tab: "s108", url: nil, macID: "mac-a"))
        #expect(restored.snapshot != nil, "renaming after reset must carry the frozen frame")
    }

    /// A reset can leave only a retained frame. Closing that tab must purge the
    /// frame even when no live model remains to enter the missing grace period.
    @Test func retainingTabsDropsAClosedTabFrozenFrameWithoutLiveModels() async throws {
        let directory = StreamedBrowserDirectory()
        let mac = FakeOpener()
        directory.opener = { mac }
        let page = try #require(directory.model(tab: "s1", url: nil))
        await show(page, on: mac)

        let units = try DecoderTests.encode(frames: 1, width: 32, height: 32)
        mac.sink("s1")?.browserFrame(BrowserStreamFrame(stream: 0, frame: 0, keyframe: true,
                                                         accessUnit: units[0], captureMicros: 0,
                                                         receivedMicros: 0, ageMicros: nil))
        await until { page.meter.frames == 1 }
        page.setVisible(false)
        page.takeSnapshot()
        await until { page.snapshot != nil }
        #expect(page.snapshot != nil, "the tab has a retained frame before it closes")

        directory.reset()
        directory.retain(tabs: ["s2"])

        let reopened = try #require(directory.model(tab: "s1", url: nil))
        #expect(reopened.snapshot == nil, "a closed tab must not resurrect its old frozen frame")
    }

    @Test func aPlaceholderTabsPageMovesToTheRealTab() async throws {
        let directory = StreamedBrowserDirectory()
        let first = FakeOpener()
        directory.opener = { first }
        let page = try #require(directory.model(tab: "new-ab12-t1", url: nil))
        await show(page, on: first)
        first.sink("new-ab12-t1")?.browserMessage(Data(#"{"t":"rb.page","url":"https://example.org/typed","title":"T","loading":false,"can_go_back":true,"can_go_forward":false}"#.utf8))
        await settle()
        directory.rename(tab: "new-ab12-t1", to: "s108")
        #expect(directory.model(tab: "s108", url: nil) === page)
        #expect(first.stream("new-ab12-t1")?.closed == false, "the open stream keeps going")
        directory.retain(tabs: ["s108"])
        await dropLink(first, ["new-ab12-t1"])
        let second = FakeOpener()
        directory.opener = { second }
        directory.linkChanged()
        await until { !second.tabs.isEmpty }
        // The same Mac host (its key stays the placeholder's): the page, history and all.
        #expect(second.tabs == ["new-ab12-t1"])
    }

    @Test func aPlaceholderRenameOnlyMovesTheOwningMacsPage() async throws {
        let directory = StreamedBrowserDirectory()
        let first = FakeOpener()
        directory.macOpener = { _ in first }
        let a = try #require(directory.model(tab: "new-same", url: nil, macID: "mac-a"))
        let b = try #require(directory.model(tab: "new-same", url: nil, macID: "mac-b"))

        directory.rename(tab: "new-same", to: "s108", macID: "mac-a")

        #expect(directory.model(tab: "s108", url: nil, macID: "mac-a") === a)
        #expect(directory.model(tab: "new-same", url: nil, macID: "mac-b") === b)
        #expect(directory.model(tab: "s108", url: nil, macID: "mac-b") !== b)
    }

    @Test func tabsTheMacNoLongerListsAreDropped() async throws {
        let directory = StreamedBrowserDirectory()
        directory.missingGrace = .zero
        let first = FakeOpener()
        directory.opener = { first }
        let a = try #require(directory.model(tab: "s1", url: nil))
        let b = try #require(directory.model(tab: "s2", url: nil))
        await show(a, on: first)
        await show(b, on: first)
        // s1's workspace closed on the Mac.
        directory.retain(tabs: ["s2"])
        #expect(first.stream("s1")?.closed == true)
        #expect(first.stream("s2")?.closed == false)
        await dropLink(first, ["s1", "s2"])

        let second = FakeOpener()
        directory.opener = { second }
        directory.linkChanged()
        await until { !second.tabs.isEmpty }
        await settle()
        #expect(second.tabs == ["s2"])
        #expect(directory.model(tab: "s1", url: nil) !== a, "a dropped tab starts over")
    }

    @Test func theShownStateReachesTheMac() async throws {
        let opener = FakeOpener()
        let model = StreamedBrowserModel(tab: "s1", url: nil) { sink in
            try await opener.openBrowser(tab: "s1", url: nil, sink: sink)
        }
        await show(model, on: opener)
        let stream = try #require(opener.stream("s1"))
        #expect(stream.sent == ["rb.open", "rb.visibility"], "a new viewer says it is shown (the host keeps the last one's state)")
        model.setVisible(false)
        model.setVisible(true)
        #expect(stream.sent == ["rb.open", "rb.visibility", "rb.visibility", "rb.visibility"])
        #expect(stream.lock.withLock { stream.messages.compactMap { $0["visible"] as? Bool } } == [true, false, true])
    }

    /// Review finding 3: a hidden page never opens by itself (an open takes
    /// the lane); one hidden while its open was on the way says so after its
    /// `rb.open`, and the shown tab tells the Mac again that it is shown.
    @Test func aHiddenPageNeverOpensAndALateHiddenOpenGivesTheLaneBack() async throws {
        let directory = StreamedBrowserDirectory()
        let opener = FakeOpener()
        directory.opener = { opener }
        let a = try #require(directory.model(tab: "s1", url: nil))
        await show(a, on: opener)
        let b = try #require(directory.model(tab: "s2", url: nil))
        b.setVisible(false)
        b.layout(points: CGSize(width: 402, height: 700), screenScale: 3)
        await settle()
        #expect(opener.tabs == ["s1"], "a hidden page does not open on layout")
        // Shown, then hidden again before its stream's welcome.
        a.setVisible(false)
        b.setVisible(true)
        b.setVisible(false)
        a.setVisible(true)
        await until { opener.sink("s2") != nil }
        let shown = try #require(opener.stream("s1"))
        func shownSaid() -> Int { shown.lock.withLock { shown.messages.filter { $0["visible"] as? Bool == true }.count } }
        let before = shownSaid()
        opener.sink("s2")?.browserMessage(Data(#"{"t":"welcome","caps":[]}"#.utf8))
        await settle()
        #expect(opener.stream("s2")?.sent == ["rb.open", "rb.visibility"])
        #expect(shownSaid() == before + 1, "the shown tab claims the lane again")
    }

    @Test func aShownPageTheMacStoppedOpensAgainAtItsAddress() async throws {
        let directory = StreamedBrowserDirectory()
        let opener = FakeOpener()
        directory.opener = { opener }
        let model = try #require(directory.model(tab: "s1", url: URL(string: "https://example.com/a")))
        await show(model, on: opener)
        opener.sink("s1")?.browserMessage(Data(#"{"t":"rb.page","url":"https://example.org/b","title":"B","loading":false,"can_go_back":true,"can_go_forward":false}"#.utf8))
        await settle()
        // The host limit stopped this tab's page.
        opener.sink("s1")?.browserClosed(code: "evicted", reason: "the Mac stopped this page")
        await until { opener.tabs.count == 2 }
        #expect(opener.tabs == ["s1", "s1"])
        #expect(opener.lock.withLock { opener.opens.last?.url } == "https://example.org/b", "reloads where it was")
    }

    @Test func aHiddenPageTheMacStoppedOpensWhenShown() async throws {
        let directory = StreamedBrowserDirectory()
        let opener = FakeOpener()
        directory.opener = { opener }
        let model = try #require(directory.model(tab: "s1", url: nil))
        await show(model, on: opener)
        model.setVisible(false)
        opener.sink("s1")?.browserClosed(code: "evicted", reason: "")
        await settle()
        #expect(opener.tabs == ["s1"])
        model.setVisible(true)
        await until { opener.tabs.count == 2 }
        #expect(opener.tabs == ["s1", "s1"])
    }

    @Test func aPageStoppedOverAndOverStopsTryingAndOffersReopen() async throws {
        let directory = StreamedBrowserDirectory()
        let opener = FakeOpener()
        directory.opener = { opener }
        let model = try #require(directory.model(tab: "s1", url: nil))
        await show(model, on: opener)
        for attempt in 2...4 {
            opener.sink("s1")?.browserClosed(code: "evicted", reason: "")
            await until { opener.tabs.count == min(attempt, 3) }
            await settle()
        }
        #expect(opener.tabs.count == 3, "two reopens without a frame, then it waits")
        guard case .waiting = model.phase else { Issue.record("expected waiting, got \(model.phase)"); return }
        #expect(model.canReopen)
        model.reopen()
        await until { opener.tabs.count == 4 }
        #expect(opener.tabs.count == 4)
    }

    @Test func aPageAnotherViewerTookWaitsWithAWayBack() async throws {
        let directory = StreamedBrowserDirectory()
        let opener = FakeOpener()
        directory.opener = { opener }
        let model = try #require(directory.model(tab: "s1", url: nil))
        await show(model, on: opener)
        opener.sink("s1")?.browserClosed(code: "replaced", reason: "another viewer opened this tab")
        await settle()
        #expect(opener.tabs == ["s1"], "never fights another viewer by itself")
        #expect(model.canReopen)
        model.reopen()
        await until { opener.tabs.count == 2 }
        #expect(opener.tabs == ["s1", "s1"])
    }
}
