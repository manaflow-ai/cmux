@testable import CmuxNextRemoteView
import Dispatch
import Foundation
import os
import Testing

/// Screen share input, copy and paste (Leo, 2026-11-19: "did you test it?"): text set on
/// either side shows on the other once the viewer carries the clipboard (cap `clipboard.text`).
@Suite struct RemoteClipboardPolicyTests {
    @Test func theSettingAndTheOwnDeviceRuleDecide() {
        #expect(RemoteClipboardPolicy.allows(.ownDevicesOnly, ownDevice: true))
        #expect(!RemoteClipboardPolicy.allows(.ownDevicesOnly, ownDevice: false))
        #expect(RemoteClipboardPolicy.allows(.always, ownDevice: false))
        #expect(!RemoteClipboardPolicy.allows(.never, ownDevice: true))
        #expect(RemoteDesktopSettings().clipboard == .ownDevicesOnly, "the default stays own devices only")
    }

    @Test func aTextTheViewerOffersArrivesAtTheHostSide() throws {
        let viewer = try #require(RemoteRdClipboard())
        let host = try #require(RemoteRdClipboard())
        #expect(try viewer.offer("héllo from the viewer"))
        let frame = try #require(viewer.popFrame(nowMicros: 1_000))
        #expect(frame.first == 1, "a stream control frame")
        #expect(host.receive(control: frame.dropFirst(5)) == "héllo from the viewer")
        #expect(try !viewer.offer("héllo from the viewer"), "the host has it: nothing queued again")
    }

    @Test func aTextOverTheBoundIsRefusedNotTruncated() throws {
        let viewer = try #require(RemoteRdClipboard())
        #expect(throws: RemoteRdClipboardError.tooLarge) {
            try viewer.offer(String(repeating: "a", count: RemoteRdClipboard.maxTextBytes + 1))
        }
        #expect(viewer.popFrame(nowMicros: 1_000) == nil)
        #expect(viewer.dropped == 1)
    }

    @Test func aHelloOnlyListsTheCapWhenTheCallerAsked() throws {
        let hello = RemoteRdHello(user: "viewer", install: "t", token: nil, caps: ["cursor"])
        let with = try #require(RemoteRdStreamTransport(carrier: NullCarrier(), hello: hello, startKey: "k", clipboard: true))
        let without = try #require(RemoteRdStreamTransport(carrier: NullCarrier(), hello: hello, startKey: "k"))
        #expect(with.hello.caps == ["cursor", RemoteRdHello.clipboardTextCap, RemoteRdHello.clipboardMediaCap])
        #expect(without.hello.caps == ["cursor"])
    }

    @Test func anImageAndFilesCrossTheCoreWholeBetweenMediaPeers() throws {
        let viewer = try #require(RemoteRdClipboard())
        let host = try #require(RemoteRdClipboard())
        viewer.setMedia(true)
        host.setMedia(true)
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + (0..<40_000).map { UInt8($0 % 251) })
        #expect(try viewer.offer(.png(png)))
        var received: RemoteClipboardItem?
        var now: UInt64 = 0
        while let due = viewer.nextDeadlineMicros {
            now = max(now, due)
            if let frame = viewer.popFrame(nowMicros: now), let item = host.receiveItem(control: frame.dropFirst(5)) { received = item }
        }
        #expect(received == .png(png))
        let files = [RemoteClipboardFile(name: "notes é.txt", data: Data("hi".utf8)), RemoteClipboardFile(name: "empty", data: Data())]
        #expect(try viewer.offer(.files(files)))
        let frame = try #require(viewer.popFrame(nowMicros: now + 1_000_000))
        #expect(host.receiveItem(control: frame.dropFirst(5)) == .files(files))
        #expect(try !host.offer(.files(files)), "the viewer has them: nothing goes back")
    }

    @Test func mediaIsRefusedWhileTheHostTakesTextOnly() throws {
        let viewer = try #require(RemoteRdClipboard())
        #expect(throws: RemoteRdClipboardError.invalid) { try viewer.offer(.png(Data([1, 2, 3]))) }
        #expect(viewer.popFrame(nowMicros: 1_000) == nil)
        viewer.setMedia(true)
        #expect(throws: RemoteRdClipboardError.tooLarge) {
            try viewer.offer(.png(Data(count: RemoteRdClipboard.maxMediaBytes + 1)))
        }
    }

    @Test func theFilesContainerRoundTrips() {
        let files = [RemoteClipboardFile(name: "a", data: Data([1, 2])), RemoteClipboardFile(name: "b.png", data: Data())]
        #expect(RemoteClipboardItem.files(container: RemoteClipboardItem.container(files)) == files)
        #expect(RemoteClipboardItem.files(container: Data([0, 5, 0x61])) == nil)
    }
}

private final class NullCarrier: RemoteRdByteCarrier, @unchecked Sendable {
    // unchecked-allow: stateless test fake
    func start(queue: DispatchQueue, events: @escaping @Sendable (RemoteRdCarrierEvent) -> Void) {}
    func send(_ bytes: Data) {}
    func cancel() {}
}

@MainActor
@Suite struct RemoteClipboardBridgeTests {
    private nonisolated final class FakePasteboard: RemoteClipboardPasteboard, Sendable {
        private struct State: Sendable {
            var changeCount = 1
            var current: String?
            var urls: [URL] = []
            var png: Data?
            var imageIsFirst = false
            var writtenFiles: [URL] = []
            var touchedOnMainThread = false
            var textReadStarted = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let onTextRead: (@Sendable () -> Void)?

        init(onTextRead: (@Sendable () -> Void)? = nil) {
            self.onTextRead = onTextRead
        }

        var changeCount: Int {
            let onMain = Thread.isMainThread
            return state.withLock {
                if onMain { $0.touchedOnMainThread = true }
                return $0.changeCount
            }
        }
        var current: String? {
            get { state.withLock { $0.current } }
            set { state.withLock { $0.current = newValue } }
        }
        var urls: [URL] {
            get { state.withLock { $0.urls } }
            set { state.withLock { $0.urls = newValue } }
        }
        var png: Data? {
            get { state.withLock { $0.png } }
            set { state.withLock { $0.png = newValue } }
        }
        var imageIsFirst: Bool {
            let onMain = Thread.isMainThread
            return state.withLock {
                if onMain { $0.touchedOnMainThread = true }
                return $0.imageIsFirst
            }
        }
        var writtenFiles: [URL] { state.withLock { $0.writtenFiles } }
        var touchedOnMainThread: Bool { state.withLock { $0.touchedOnMainThread } }
        var textReadStarted: Int { state.withLock { $0.textReadStarted } }

        func text() -> String? {
            let onMain = Thread.isMainThread
            state.withLock {
                if onMain { $0.touchedOnMainThread = true }
                $0.textReadStarted += 1
            }
            onTextRead?()
            return state.withLock { $0.current }
        }
        func fileURLs() -> [URL] {
            let onMain = Thread.isMainThread
            return state.withLock {
                if onMain { $0.touchedOnMainThread = true }
                return $0.urls
            }
        }
        func imagePNG() -> Data? {
            let onMain = Thread.isMainThread
            return state.withLock {
                if onMain { $0.touchedOnMainThread = true }
                return $0.png
            }
        }
        func setText(_ text: String) -> Int {
            let onMain = Thread.isMainThread
            return state.withLock {
                if onMain { $0.touchedOnMainThread = true }
                Self.clear(&$0)
                $0.current = text
                return $0.changeCount
            }
        }
        func setPNG(_ png: Data) -> Int {
            let onMain = Thread.isMainThread
            return state.withLock {
                if onMain { $0.touchedOnMainThread = true }
                Self.clear(&$0)
                $0.png = png
                $0.imageIsFirst = true
                return $0.changeCount
            }
        }
        func setFiles(_ urls: [URL]) -> Int {
            let onMain = Thread.isMainThread
            return state.withLock {
                if onMain { $0.touchedOnMainThread = true }
                Self.clear(&$0)
                $0.urls = urls
                $0.writtenFiles = urls
                $0.current = urls.map(\.lastPathComponent).joined(separator: "\n")
                return $0.changeCount
            }
        }
        private static func clear(_ state: inout State) {
            state.current = nil
            state.urls = []
            state.png = nil
            state.imageIsFirst = false
            state.changeCount += 1
        }
        func copyElsewhere(_ text: String) {
            state.withLock {
                Self.clear(&$0)
                $0.current = text
            }
        }
        func copyPNGElsewhere(_ png: Data) {
            state.withLock {
                Self.clear(&$0)
                $0.png = png
                $0.imageIsFirst = true
            }
        }
    }

    private final class FakeChannel: RemoteClipboardChannel, @unchecked Sendable {
        // unchecked-allow: test fake, touched from the main actor only
        var offered: [RemoteClipboardItem] = []
        var clipboardCarriesMedia = true
        let stream: AsyncStream<RemoteClipboardItem>
        let continuation: AsyncStream<RemoteClipboardItem>.Continuation
        init() { (stream, continuation) = AsyncStream.makeStream(of: RemoteClipboardItem.self) }
        func clipboardItems() -> AsyncStream<RemoteClipboardItem> { stream }
        func offerClipboard(_ item: RemoteClipboardItem) { offered.append(item) }
    }

    /// Waits up to 2 s for `done` (the bridge's pasteboard and file reads/writes run off the main thread).
    private func eventually(_ done: () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-rd-clipboard-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aCopyWhileHoldingControlIsOfferedOnce() async {
        let pasteboard = FakePasteboard()
        let channel = FakeChannel()
        let bridge = RemoteClipboardBridge(channel: channel, pasteboard: pasteboard, holdsControl: { true })
        bridge.start()
        await bridge.flushForTesting()
        #expect(channel.offered.isEmpty, "what was on the pasteboard at the start is not a change")
        pasteboard.copyElsewhere("from the viewer Mac")
        bridge.checkNow()
        await bridge.flushForTesting()
        bridge.checkNow()
        await bridge.flushForTesting()
        #expect(channel.offered == [.text("from the viewer Mac")])
        #expect(!pasteboard.touchedOnMainThread, "pasteboard reads must stay off the main thread")
        bridge.stop()
    }

    @Test func aCopyWhileViewOnlyIsNeverSentLater() async {
        let pasteboard = FakePasteboard()
        let channel = FakeChannel()
        let control = OSAllocatedUnfairLock(initialState: false)
        let bridge = RemoteClipboardBridge(channel: channel, pasteboard: pasteboard, holdsControl: { control.withLock { $0 } })
        bridge.start()
        await bridge.flushForTesting()
        pasteboard.copyElsewhere("private")
        bridge.checkNow()
        await bridge.flushForTesting()
        control.withLock { $0 = true }
        bridge.checkNow()
        await bridge.flushForTesting()
        #expect(channel.offered.isEmpty)
        bridge.stop()
    }

    @Test func theHostsTextLandsOnThePasteboardAndIsNotSentBack() async {
        let pasteboard = FakePasteboard()
        let channel = FakeChannel()
        let bridge = RemoteClipboardBridge(channel: channel, pasteboard: pasteboard, holdsControl: { true })
        bridge.start()
        await bridge.flushForTesting()
        channel.continuation.yield(.text("from the host"))
        await eventually { pasteboard.current == "from the host" }
        await bridge.flushForTesting()
        #expect(pasteboard.current == "from the host")
        bridge.checkNow()
        await bridge.flushForTesting()
        #expect(channel.offered.isEmpty)
        #expect(!pasteboard.touchedOnMainThread)
        bridge.stop()
    }

    @Test func aCopyOfFilesGoesAsFilesNotTheirNames() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("report.pdf")
        try Data("pdf".utf8).write(to: file)
        let pasteboard = FakePasteboard()
        let channel = FakeChannel()
        let bridge = RemoteClipboardBridge(channel: channel, pasteboard: pasteboard, holdsControl: { true })
        bridge.start()
        await bridge.flushForTesting()
        pasteboard.copyElsewhere("report.pdf")
        pasteboard.urls = [file, dir]
        pasteboard.png = Data([1])
        bridge.checkNow()
        await bridge.flushForTesting()
        #expect(channel.offered == [.files([RemoteClipboardFile(name: "report.pdf", data: Data("pdf".utf8))])])
        // A host that takes text only gets the names.
        channel.clipboardCarriesMedia = false
        pasteboard.copyElsewhere("report.pdf")
        pasteboard.urls = [file]
        bridge.checkNow()
        await bridge.flushForTesting()
        #expect(channel.offered.last == .text("report.pdf"))
        bridge.stop()
    }

    @Test func anImageGoesWhenItIsTheCopyAndTextWinsOtherwise() async {
        let pasteboard = FakePasteboard()
        let channel = FakeChannel()
        let bridge = RemoteClipboardBridge(channel: channel, pasteboard: pasteboard, holdsControl: { true })
        bridge.start()
        await bridge.flushForTesting()
        // A screenshot.
        pasteboard.copyPNGElsewhere(Data([9, 9]))
        bridge.checkNow()
        await bridge.flushForTesting()
        // A spreadsheet copy: text first, a rendered picture after it.
        pasteboard.copyElsewhere("A1\tB1")
        pasteboard.png = Data([7])
        bridge.checkNow()
        await bridge.flushForTesting()
        // An image with no text at all.
        pasteboard.copyElsewhere("")
        pasteboard.current = nil
        pasteboard.png = Data([5])
        bridge.checkNow()
        await bridge.flushForTesting()
        #expect(channel.offered == [.png(Data([9, 9])), .text("A1\tB1"), .png(Data([5]))])
        bridge.stop()
    }

    @Test func aMediaCopyWhileViewOnlyIsNeverSent() async {
        let pasteboard = FakePasteboard()
        let channel = FakeChannel()
        let bridge = RemoteClipboardBridge(channel: channel, pasteboard: pasteboard, holdsControl: { false })
        bridge.start()
        await bridge.flushForTesting()
        pasteboard.copyPNGElsewhere(Data([1, 2]))
        bridge.checkNow()
        await bridge.flushForTesting()
        #expect(channel.offered.isEmpty)
        bridge.stop()
    }

    @Test func theHostsImageAndFilesLandOnThePasteboardAndAreNotSentBack() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let pasteboard = FakePasteboard()
        let channel = FakeChannel()
        let bridge = RemoteClipboardBridge(channel: channel, pasteboard: pasteboard, stage: RemoteClipboardFileStage(root: root, keep: 2),
                                           holdsControl: { true })
        bridge.start()
        await bridge.flushForTesting()
        channel.continuation.yield(.png(Data([4, 2])))
        await eventually { pasteboard.png == Data([4, 2]) }
        await bridge.flushForTesting()
        #expect(pasteboard.png == Data([4, 2]))
        let files = [RemoteClipboardFile(name: "a.txt", data: Data("one".utf8))]
        channel.continuation.yield(.files(files))
        await eventually { !pasteboard.writtenFiles.isEmpty }
        await bridge.flushForTesting()
        let written = try #require(pasteboard.writtenFiles.first)
        #expect(written.lastPathComponent == "a.txt")
        #expect(try Data(contentsOf: written) == Data("one".utf8))
        bridge.checkNow()
        await bridge.flushForTesting()
        #expect(channel.offered.isEmpty)
        bridge.stop()
    }

    /// Regression test for cmux#77182: polling pasteboard checks never block the main thread.
    @Test func pasteboardChecksRunOffTheMainThreadWithoutBlockingCheckNow() async {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let pasteboard = FakePasteboard {
            _ = release.wait(timeout: .now() + .seconds(5))
        }
        let channel = FakeChannel()
        let bridge = RemoteClipboardBridge(channel: channel, pasteboard: pasteboard, holdsControl: { true })
        bridge.start()
        await bridge.flushForTesting()

        pasteboard.copyElsewhere("slow copy")
        bridge.checkNow()
        // checkNow() returns immediately while the off-main read is still blocked.
        #expect(channel.offered.isEmpty)
        await eventually { pasteboard.textReadStarted == 1 }
        #expect(!pasteboard.touchedOnMainThread, "RemoteClipboardBridge read the pasteboard on the main thread")

        release.signal()
        await bridge.flushForTesting()
        #expect(channel.offered == [.text("slow copy")])
        bridge.stop()
    }

    @Test func theStageKeepsItsLastFoldersAndRefusesAPathName() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = RemoteClipboardFileStage(root: root, keep: 2)
        let first = try stage.write([RemoteClipboardFile(name: "x", data: Data())])
        _ = try stage.write([RemoteClipboardFile(name: "x", data: Data())])
        _ = try stage.write([RemoteClipboardFile(name: "x", data: Data())])
        #expect(!FileManager.default.fileExists(atPath: first[0].path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 2)
        #expect(throws: (any Error).self) { try stage.write([RemoteClipboardFile(name: "../escape", data: Data())]) }
    }
}
