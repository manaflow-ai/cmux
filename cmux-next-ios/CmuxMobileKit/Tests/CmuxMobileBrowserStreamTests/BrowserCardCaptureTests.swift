import CmuxMobileTransport
import CoreGraphics
import Foundation
import Testing
@testable import CmuxMobileBrowserStream

/// The fake link takes card previews as a real one does: a stream of the named host, no first page.
extension FakeOpener {
    func openBrowserPreview(tab: String, sink: any BrowserStreamSink) async throws -> any BrowserStreamConnection {
        try await openBrowser(tab: tab, url: nil, sink: sink)
    }
}

/// A link that takes no previews (the protocol's default: a demo link).
private final class PlainOpener: BrowserStreamOpening, @unchecked Sendable {
    func openBrowser(tab: String, url: String?, sink: any BrowserStreamSink) async throws -> any BrowserStreamConnection { FakeStream() }
}

/// A browser card's picture taken from the Mac without opening its tab, against a fake link:
/// one at a time, on the phone's one preview host, cancelled the moment a page opens, never when
/// the Mac would have no browser host to spare; and the pictures kept on disk across a relaunch.
@MainActor @Suite(.timeLimit(.minutes(2))) struct BrowserCardCaptureTests {
    private let mac = "mac-1"
    private let address = URL(string: "https://example.com/")!
    private let screen = RemoteBrowserWire.Screen(cssWidth: 402, cssHeight: 722, scale: 2)

    private func until(_ check: () -> Bool) async {
        for _ in 0..<600 where !check() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func directory(_ opener: FakeOpener, store: BrowserCardStore? = nil) -> StreamedBrowserDirectory {
        let directory = StreamedBrowserDirectory()
        directory.opener = { opener }
        directory.macOpener = { _ in opener }
        directory.cards.store = store
        directory.cards.accountID = { "acct" }
        directory.cards.macTakesPreviews = { _ in true }
        directory.cards.makeHostKey = { "cardpreview-test" }
        return directory
    }

    private func list(_ directory: StreamedBrowserDirectory, _ tabs: [String]) {
        directory.loadCards(tabs.map { .init(tab: $0, lastingID: "tab_\($0)", address: address) }, macID: mac, screen: screen)
    }

    private func send(_ opener: FakeOpener, _ tab: String, _ json: String) {
        opener.sink(tab)?.browserMessage(Data(json.utf8))
    }

    /// The page loads and paints: real H.264, as the Mac sends it.
    private func loadPage(_ opener: FakeOpener, host: String) async throws {
        send(opener, host, ##"{"t":"rb.page","url":"https://example.com/","title":"Example","loading":true,"background":"#f0f0f2"}"##)
        let units = try DecoderTests.encode(frames: 3, width: 320, height: 576)
        for (n, unit) in units.enumerated() {
            opener.sink(host)?.browserFrame(BrowserStreamFrame(stream: 0, frame: UInt32(n), keyframe: n == 0, accessUnit: unit,
                                                               captureMicros: 0, receivedMicros: 0, ageMicros: nil))
        }
        send(opener, host, ##"{"t":"rb.page","url":"https://example.com/","title":"Example","loading":false,"background":"#f0f0f2"}"##)
    }

    /// A tab shown and laid out: its own stream opens.
    private func show(_ directory: StreamedBrowserDirectory, _ tab: String, on opener: FakeOpener) async throws {
        let model = try #require(directory.model(tab: tab, url: address, macID: mac))
        model.setVisible(true)
        model.layout(points: CGSize(width: 402, height: 722), screenScale: 3)
        await until { opener.sink(tab) != nil }
    }

    @Test func aCaptureOpensThePreviewHostLoadsTheAddressAndGivesTheCardItsPicture() async throws {
        let opener = FakeOpener()
        let store = BrowserCardStore(directory: BrowserCardStoreTests.folder())
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let directory = directory(opener, store: store)
        list(directory, ["s1"])
        #expect(!directory.cardState(tab: "s1", macID: mac).hasPicture)
        let capture = Task { await directory.captureCard(tab: "s1", macID: mac, address: address, screen: screen) }
        await until { opener.sink("cardpreview-test") != nil }
        // The tab's own host is never opened: only the phone's preview host, with no first page.
        #expect(opener.tabs == ["cardpreview-test"])
        #expect(opener.opens.first?.url == nil)
        send(opener, "cardpreview-test", #"{"t":"welcome","caps":[]}"#)
        let stream = try #require(opener.stream("cardpreview-test"))
        await until { stream.sent.contains("rb.navigate") }
        #expect(stream.sent == ["rb.open", "rb.visibility", "rb.navigate"])
        let open = try #require(stream.lock.withLock { stream.messages.first })
        #expect(open["tab"] as? String == "cardpreview-test")
        #expect((open["screen"] as? [String: Any])?["css_width"] as? Int == 402)
        #expect((open["screen"] as? [String: Any])?["css_height"] as? Int == 722)
        #expect((open["caps"] as? [String: Any])?["max_fps"] as? Int == 10)
        #expect(stream.lock.withLock { stream.messages[2]["url"] as? String } == "https://example.com/")
        try await loadPage(opener, host: "cardpreview-test")
        #expect(await capture.value == .captured)
        // The stream is closed (the Mac stops the preview's host with it); nothing more is sent.
        #expect(stream.sent == ["rb.open", "rb.visibility", "rb.navigate"])
        #expect(stream.isClosed)
        #expect(!directory.isCapturingCard)
        // The card shows the picture, on the page's background, and the disk keeps it.
        let state = directory.cardState(tab: "s1", macID: mac)
        #expect(state.hasPicture)
        #expect(state.pictureSource == "https://example.com/")
        #expect(!state.opened)
        let model = try #require(directory.model(tab: "s1", url: address, macID: mac))
        #expect(model.snapshot?.image.width == 320)
        #expect(model.topColorHex == "#f0f0f2")
        store.flush()
        let key = BrowserCardKey(accountID: "acct", macID: mac, tabID: "tab_s1", kind: .stream, width: 402, scale: 2)
        #expect(FileManager.default.fileExists(atPath: store.url(for: key).path))
        #expect(directory.cards.captured == 1)
    }

    @Test func onlyOneCaptureRunsAtATime() async throws {
        let opener = FakeOpener()
        let directory = directory(opener)
        list(directory, ["s1", "s2"])
        let first = Task { await directory.captureCard(tab: "s1", macID: mac, address: address, screen: screen) }
        await until { directory.isCapturingCard }
        #expect(await directory.captureCard(tab: "s2", macID: mac, address: address, screen: screen) == .busy)
        directory.cancelCardCapture()
        #expect(await first.value == .cancelled)
        #expect(!directory.isCapturingCard)
        #expect(opener.tabs.allSatisfy { $0 == "cardpreview-test" }, "no tab's own host was opened")
    }

    @Test func aPageThatOpensEndsTheCaptureAtOnce() async throws {
        let opener = FakeOpener()
        let directory = directory(opener)
        list(directory, ["s1", "s2"])
        let capture = Task { await directory.captureCard(tab: "s1", macID: mac, address: address, screen: screen) }
        await until { opener.sink("cardpreview-test") != nil }
        send(opener, "cardpreview-test", #"{"t":"welcome","caps":[]}"#)
        let stream = try #require(opener.stream("cardpreview-test"))
        await until { stream.sent.contains("rb.navigate") }
        // The person opens another tab: its stream opens, and the capture's is closed first.
        try await show(directory, "s2", on: opener)
        #expect(await capture.value == .cancelled)
        #expect(stream.isClosed)
        #expect(opener.tabs == ["cardpreview-test", "s2"])
        #expect(!directory.cardState(tab: "s1", macID: mac).hasPicture)
    }

    @Test func aCaptureCancelledBeforeItsStreamOpenedNeverStarts() async throws {
        let opener = FakeOpener()
        let directory = directory(opener)
        list(directory, ["s1"])
        let capture = Task { await directory.captureCard(tab: "s1", macID: mac, address: address, screen: screen) }
        capture.cancel()
        #expect(await capture.value == .cancelled)
        #expect(!directory.isCapturingCard)
    }

    @Test func aMacThatDoesNotSayItTakesPreviewsIsNeverAsked() async throws {
        let opener = FakeOpener()
        let directory = directory(opener)
        // An older Mac: it would start an ordinary host for the preview and keep it.
        directory.cards.macTakesPreviews = { _ in false }
        list(directory, ["s1"])
        #expect(!directory.takesCardPreviews(macID: mac))
        #expect(await directory.captureCard(tab: "s1", macID: mac, address: address, screen: screen) == .unavailable)
        #expect(opener.tabs.isEmpty, "nothing was opened on the Mac")
        #expect(!directory.isCapturingCard)
    }

    @Test func aMacWithNoHostFreeGivesNoPicture() async throws {
        for code in ["no_room", "evicted"] {
            let opener = FakeOpener()
            let directory = directory(opener)
            list(directory, ["s1"])
            let capture = Task { await directory.captureCard(tab: "s1", macID: mac, address: address, screen: screen) }
            await until { opener.sink("cardpreview-test") != nil }
            // `no_room`: every host is in use. `evicted`: a page needed this one's room.
            opener.sink("cardpreview-test")?.browserClosed(code: code, reason: "every browser host on this Mac is in use")
            #expect(await capture.value == .noSlot, "\(code)")
            #expect(!directory.cardState(tab: "s1", macID: mac).hasPicture)
            #expect(!directory.isCapturingCard)
        }
    }

    @Test func aRefusedOrClosedPreviewFails() async throws {
        let opener = FakeOpener()
        let directory = directory(opener)
        list(directory, ["s1"])
        let capture = Task { await directory.captureCard(tab: "s1", macID: mac, address: address, screen: screen) }
        await until { opener.sink("cardpreview-test") != nil }
        opener.sink("cardpreview-test")?.browserClosed(code: "unavailable", reason: "this Mac does not stream browser tabs")
        #expect(await capture.value == .failed("this Mac does not stream browser tabs"))
        #expect(!directory.cardState(tab: "s1", macID: mac).hasPicture)
        #expect(!directory.isCapturingCard)
    }

    @Test func aLinkThatTakesNoPreviewsSaysSo() async throws {
        let directory = StreamedBrowserDirectory()
        let opener = PlainOpener()
        directory.opener = { opener }
        directory.macOpener = { _ in opener }
        directory.cards.store = nil
        directory.cards.macTakesPreviews = { _ in true }
        directory.cards.makeHostKey = { "cardpreview-test" }
        list(directory, ["s1"])
        #expect(await directory.captureCard(tab: "s1", macID: mac, address: address, screen: screen) == .unavailable)
        #expect(!directory.isCapturingCard)
    }

    @Test func aTabThatWasOpenedKeepsItsOwnPictureOverACapture() async throws {
        let opener = FakeOpener()
        let directory = directory(opener)
        list(directory, ["s1"])
        let capture = Task { await directory.captureCard(tab: "s1", macID: mac, address: address, screen: screen) }
        await until { opener.sink("cardpreview-test") != nil }
        send(opener, "cardpreview-test", #"{"t":"welcome","caps":[]}"#)
        // The tab's own page opens while the capture runs: the capture ends and gives it nothing.
        try await show(directory, "s1", on: opener)
        #expect(await capture.value == .cancelled)
        #expect(directory.cardState(tab: "s1", macID: mac).opened)
        #expect(try #require(directory.model(tab: "s1", url: address, macID: mac)).snapshot == nil)
    }

    @Test func aPictureOnDiskIsTheCardsAfterARelaunchAndGoesWhenTheTabCloses() async throws {
        let store = BrowserCardStore(directory: BrowserCardStoreTests.folder())
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let key = BrowserCardKey(accountID: "acct", macID: mac, tabID: "tab_s1", kind: .stream, width: 402, scale: 2)
        store.save(BrowserCardStoreTests.picture(width: 804, height: 1444),
                   info: .init(source: "https://example.com/", page: "https://example.com/", takenAt: 77, background: "#102030", own: false),
                   for: key)
        // A new launch: nothing in memory, the Mac lists the tab (under another surface number).
        let opener = FakeOpener()
        let directory = directory(opener, store: store)
        directory.loadCards([.init(tab: "s9", lastingID: "tab_s1", address: address)], macID: mac, screen: screen)
        await until { directory.cardState(tab: "s9", macID: mac).hasPicture }
        let state = directory.cardState(tab: "s9", macID: mac)
        #expect(state.hasPicture)
        #expect(state.takenAt == 77)
        #expect(state.pictureSource == "https://example.com/")
        // The card's model starts with it; no stream was opened for it.
        let model = try #require(directory.model(tab: "s9", url: address, macID: mac))
        #expect(model.snapshot?.image.width == 804)
        #expect(model.topColorHex == "#102030")
        #expect(opener.tabs.isEmpty)
        // Another page size has no picture yet.
        let wide = RemoteBrowserWire.Screen(cssWidth: 430, cssHeight: 760, scale: 2)
        directory.loadCards([.init(tab: "s8", lastingID: "tab_s1", address: address)], macID: mac, screen: wide)
        store.flush()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!directory.cardState(tab: "s8", macID: mac).hasPicture)
        // The tab closes: its picture leaves the disk.
        directory.drop(tab: "s9", macID: mac)
        store.flush()
        #expect(!FileManager.default.fileExists(atPath: store.url(for: key).path))
        #expect(!directory.cardState(tab: "s9", macID: mac).hasPicture)
    }

    @Test func aTabNeverOpenedThatItsMacNoLongerListsLosesItsPicture() async throws {
        let store = BrowserCardStore(directory: BrowserCardStoreTests.folder())
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let key = BrowserCardKey(accountID: "acct", macID: mac, tabID: "tab_s1", kind: .stream, width: 402, scale: 2)
        store.save(BrowserCardStoreTests.picture(width: 804, height: 1444), info: .init(source: nil, page: nil, takenAt: 1), for: key)
        let directory = directory(FakeOpener(), store: store)
        directory.missingGrace = .zero
        list(directory, ["s1"])
        await until { directory.cardState(tab: "s1", macID: mac).hasPicture }
        // Still listed: kept.
        directory.retain(tabs: ["s1"])
        store.flush()
        #expect(FileManager.default.fileExists(atPath: store.url(for: key).path))
        // Closed on the Mac: no model was ever made for it, and its picture goes all the same.
        directory.retain(tabs: [])
        store.flush()
        #expect(!FileManager.default.fileExists(atPath: store.url(for: key).path))
        #expect(!directory.cardState(tab: "s1", macID: mac).hasPicture)
    }

    @Test func aPagesOwnPictureIsKeptOnDisk() async throws {
        let opener = FakeOpener()
        let store = BrowserCardStore(directory: BrowserCardStoreTests.folder())
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let directory = directory(opener, store: store)
        list(directory, ["s1"])
        try await show(directory, "s1", on: opener)
        let model = try #require(directory.model(tab: "s1", url: address, macID: mac))
        let units = try DecoderTests.encode(frames: 2, width: 320, height: 576)
        for (n, unit) in units.enumerated() {
            opener.sink("s1")?.browserFrame(BrowserStreamFrame(stream: 0, frame: UInt32(n), keyframe: n == 0, accessUnit: unit,
                                                               captureMicros: 0, receivedMicros: 0, ageMicros: nil))
        }
        await until { model.showsPicture }
        // Leaving the page for the grid takes its card's picture.
        model.freeze(true)
        await until { model.snapshot != nil }
        store.flush()
        let key = BrowserCardKey(accountID: "acct", macID: mac, tabID: "tab_s1", kind: .stream, width: 402, scale: 2)
        await until { store.flush(); return FileManager.default.fileExists(atPath: store.url(for: key).path) }
        #expect(FileManager.default.fileExists(atPath: store.url(for: key).path))
        #expect(directory.cardState(tab: "s1", macID: mac).opened)
        #expect(directory.cardState(tab: "s1", macID: mac).ownPicture)
    }
}
