import AppKit
@testable import CmuxNextHome
import CmuxNextHomeModel
import Dispatch
import os
import Testing

/// The Chief composer's + menu: Attach Files or Images… first, then the recent clipboard
/// (`home.clipboardHistory`). The history's rules are a value (`HomeClipboardLog`), checked here
/// over generated copy sequences, and the reader runs over a fake pasteboard (a ci-step mini has
/// no pasteboard server).
@MainActor
struct HomeClipboardHistoryTests {
    private nonisolated struct Board: HomePasteboardReadable, Sendable {
        var types: [NSPasteboard.PasteboardType: Data] = [:]
        var text: String?
        var fileURLs: [URL] = []

        func hasType(_ wanted: [NSPasteboard.PasteboardType]) -> Bool {
            wanted.contains { $0 == .string ? text != nil : ($0 == .fileURL ? !fileURLs.isEmpty : types[$0] != nil) }
        }
        func data(forType type: NSPasteboard.PasteboardType) -> Data? { types[type] }
        func string(forType type: NSPasteboard.PasteboardType) -> String? { type == .string ? text : nil }
    }

    private nonisolated final class Source: HomeClipboardSource, Sendable {
        private struct State: Sendable {
            var changeCount = 0
            var board = Board()
            var readsWithoutAsking = true
            var reads = 0
            var readOnMainThread = false
            var startedReads = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let gate: (@Sendable (Int) -> Void)?

        init(gate: (@Sendable (Int) -> Void)? = nil) {
            self.gate = gate
        }

        var readsWithoutAsking: Bool {
            get { state.withLock { $0.readsWithoutAsking } }
            set { state.withLock { $0.readsWithoutAsking = newValue } }
        }

        var reads: Int { state.withLock { $0.reads } }
        var readOnMainThread: Bool { state.withLock { $0.readOnMainThread } }
        var startedReads: Int { state.withLock { $0.startedReads } }

        func copy(_ board: Board) {
            state.withLock {
                $0.board = board
                $0.changeCount += 1
            }
        }

        func read(backgroundRead: Bool, readAtDefaultAccess: Bool, lastChangeCount: Int?) -> HomeClipboardRead {
            let onMain = Thread.isMainThread
            let callIndex = state.withLock { state -> Int in
                if onMain { state.readOnMainThread = true }
                state.startedReads += 1
                return state.startedReads
            }
            gate?(callIndex)
            return state.withLock { state -> HomeClipboardRead in
                if backgroundRead, !state.readsWithoutAsking { return .blockedByPrivacy }
                guard state.changeCount != lastChangeCount else { return .unchanged }
                state.reads += 1
                return .read(changeCount: state.changeCount, content: HomeClipboardLog.content(of: state.board))
            }
        }
    }

    private static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    /// Waits up to 2 s for `done` (off-main clipboard reads settle on BackgroundWork's `.system` lane).
    private func eventually(_ done: () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: What is kept

    @Test func textAndPicturesAreKept() {
        #expect(HomeClipboardLog.content(of: Board(text: "hello world")) == .text("hello world"))
        #expect(HomeClipboardLog.content(of: Board(types: [.png: Self.png]))
            == .image(Self.png, typeIdentifier: NSPasteboard.PasteboardType.png.rawValue))
        // A browser's Copy Image (the picture plus its link) is the picture, as a paste attaches it.
        #expect(HomeClipboardLog.content(of: Board(types: [.png: Self.png], text: "https://example.com/cat.png"))
            == .image(Self.png, typeIdentifier: NSPasteboard.PasteboardType.png.rawValue))
        // Rich text with a picture of itself is the text.
        #expect(HomeClipboardLog.content(of: Board(types: [.png: Self.png], text: "a paragraph")) == .text("a paragraph"))
    }

    @Test func markedFilesBlankAndOversizedCopiesAreSkipped() {
        for marker in HomeClipboardLog.skippedTypes {
            #expect(HomeClipboardLog.content(of: Board(types: [marker: Data()], text: "hunter2")) == nil, "\(marker.rawValue)")
            #expect(HomeClipboardLog.content(of: Board(types: [marker: Data(), .png: Self.png])) == nil, "\(marker.rawValue)")
        }
        // The markers cmux's own password copy writes (ConcealedPasteboard) are among them.
        #expect(HomeClipboardLog.skippedTypes.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")))
        #expect(HomeClipboardLog.skippedTypes.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")))
        #expect(HomeClipboardLog.content(of: Board(text: "x.txt", fileURLs: [URL(fileURLWithPath: "/tmp/x.txt")])) == nil)
        #expect(HomeClipboardLog.content(of: Board(text: "  \n\t ")) == nil)
        #expect(HomeClipboardLog.content(of: Board(text: String(repeating: "a", count: HomeClipboardLog.maxTextBytes + 1))) == nil)
        // A picture of any size is kept (the attachment policy judges it when it is attached).
        let huge = Data(count: 12 * 1024 * 1024)
        #expect(HomeClipboardLog.content(of: Board(types: [.png: huge])) == .image(huge, typeIdentifier: NSPasteboard.PasteboardType.png.rawValue))
    }

    // MARK: The log's invariants

    /// Over random copy sequences: newest first, no repeats, never over the caps, each change count read once.
    @Test func randomCopySequencesKeepTheInvariants() {
        var rng = SplitMix(seed: 0x22_6000)
        for _ in 0..<200 {
            let capacity = Int.random(in: 1...8, using: &rng)
            let maxBytes = Int.random(in: 4...64, using: &rng)
            var log = HomeClipboardLog(capacity: capacity, maxTotalBytes: maxBytes)
            var count = 0
            var lastKept: HomeClipboardContent?
            for _ in 0..<40 {
                // Sometimes the same change count again (an activation with no new copy).
                if Bool.random(using: &rng) || count == 0 { count += 1 }
                let roll = Int.random(in: 0..<10, using: &rng)
                let content: HomeClipboardContent? = roll == 0 ? nil
                    : roll < 7 ? .text(String(repeating: "t", count: Int.random(in: 1...6, using: &rng)))
                    : .image(Data(repeating: UInt8(roll), count: Int.random(in: 1...6, using: &rng)), typeIdentifier: "public.png")
                let fresh = log.needsRead(changeCount: count)
                let before = log
                let changed = log.record(content, changeCount: count)
                if !fresh { #expect(log == before && !changed) }
                if fresh, let content {
                    #expect(log.entries.first?.content == content)
                    lastKept = content
                }
                #expect(log.entries.count <= capacity)
                #expect(Set(log.entries.map(\.content)).count == log.entries.count)
                #expect(log.entries.map(\.id) == log.entries.map(\.id).sorted(by: >))
                let total = log.entries.reduce(0) { $0 + $1.content.byteCount }
                #expect(total <= maxBytes || log.entries.count == 1)
                if let lastKept { #expect(log.entries.first?.content == lastKept) }
            }
        }
    }

    @Test func aRepeatedCopyMovesToTheFront() {
        var log = HomeClipboardLog()
        log.record(.text("a"), changeCount: 1)
        log.record(.text("b"), changeCount: 2)
        log.record(.text("a"), changeCount: 3)
        #expect(log.entries.map(\.content) == [.text("a"), .text("b")])
        #expect(log.newest(1).map(\.content) == [.text("a")])
    }

    // MARK: Reading the pasteboard

    @Test func readsOnlyWhenTheClipboardChangedAndWhileOn() async {
        let source = Source()
        let history = HomeClipboardHistory(pasteboard: source)
        // Off until the app wires the setting.
        source.copy(Board(text: "first"))
        #expect(await history.recent(6).isEmpty)
        #expect(source.reads == 0)
        history.isEnabled = { true }
        #expect(await history.recent(6).map(\.content) == [.text("first")])
        #expect(await history.recent(6).count == 1)
        #expect(source.reads == 1, "the same change count is read once")
        #expect(!source.readOnMainThread, "pasteboard reads must run off the main thread")
        source.copy(Board(text: "second"))
        await history.recordIfAllowed(backgroundRead: true)
        #expect(await history.recent(6).map(\.content) == [.text("second"), .text("first")])

        // Off: nothing is read, and the history goes.
        var on = false
        history.isEnabled = { on }
        source.copy(Board(text: "third"))
        let reads = source.reads
        await history.recordIfAllowed(backgroundRead: true)
        #expect(await history.recent(6).isEmpty)
        #expect(history.log.entries.isEmpty)
        #expect(source.reads == reads)
        on = true
        #expect(await history.recent(6).map(\.content) == [.text("third")])
    }

    @Test func anActivationNeverReadsWhereTheSystemWouldAsk() async {
        let source = Source()
        source.readsWithoutAsking = false
        let history = HomeClipboardHistory(pasteboard: source)
        history.isEnabled = { true }
        source.copy(Board(text: "secret"))
        await history.recordIfAllowed(backgroundRead: true)
        #expect(source.reads == 0)
        // Opening the + menu is the person's own click: it reads.
        #expect(await history.recent(6).map(\.content) == [.text("secret")])
    }

    /// Regression test for cmux#77182: activation reads run off the main thread so a slow
    /// `pboard` daemon or lazy pasteboard provider never stalls `MainActor`.
    @Test func activationReadsOffTheMainThreadWithoutBlocking() async {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let source = Source { _ in
            _ = release.wait(timeout: .now() + .seconds(5))
        }
        let history = HomeClipboardHistory(pasteboard: source)
        history.isEnabled = { true }
        source.copy(Board(text: "from-other-app"))

        // Must return immediately on MainActor even while the pasteboard read is blocked.
        history.appDidBecomeActive()
        #expect(history.log.entries.isEmpty)
        await eventually { source.startedReads == 1 }
        #expect(source.startedReads == 1)
        #expect(!source.readOnMainThread, "activation read ran on the main thread")

        release.signal()
        await eventually { history.log.entries.map(\.content) == [.text("from-other-app")] }
        #expect(history.log.entries.map(\.content) == [.text("from-other-app")])
    }

    /// Turning `home.clipboardHistory` off while an off-main read is in flight discards the stale read.
    @Test func disablingWhileReadIsInFlightDropsTheStaleEntry() async {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let source = Source { _ in
            _ = release.wait(timeout: .now() + .seconds(5))
        }
        let history = HomeClipboardHistory(pasteboard: source)
        var enabled = true
        history.isEnabled = { enabled }
        source.copy(Board(text: "stale-secret"))

        history.appDidBecomeActive()
        await eventually { source.startedReads == 1 }

        enabled = false
        #expect(await history.recent(6).isEmpty)
        release.signal()
        await eventually { source.reads == 1 }
        // Give the main actor a turn in case the stale task tried to commit.
        try? await Task.sleep(for: .milliseconds(25))
        #expect(history.log.entries.isEmpty, "stale in-flight read must not re-populate a disabled history")
    }

    /// Multiple activations while a pasteboard read is blocked coalesce to at most one follow-up read.
    @Test func rapidActivationsCoalesceWhileReadIsInFlight() async {
        let releaseFirst = DispatchSemaphore(value: 0)
        defer { releaseFirst.signal() }
        let source = Source { call in
            if call == 1 { _ = releaseFirst.wait(timeout: .now() + .seconds(5)) }
        }
        let history = HomeClipboardHistory(pasteboard: source)
        history.isEnabled = { true }
        source.copy(Board(text: "first"))

        history.appDidBecomeActive()
        await eventually { source.startedReads == 1 }

        // Five more activations arrive while the first read is still blocked.
        source.copy(Board(text: "latest"))
        for _ in 0..<5 { history.appDidBecomeActive() }

        releaseFirst.signal()
        await eventually { history.log.entries.first?.content == .text("latest") }
        #expect(history.log.entries.first?.content == .text("latest"))
        #expect(source.startedReads == 2, "rapid activations should coalesce into a single follow-up read")
    }

    /// Opening the `+` menu when the pasteboard is hung returns cached entries promptly instead of hanging.
    @Test func recentTimesOutOnHungPasteboardAndReturnsCachedEntries() async {
        let releaseHung = DispatchSemaphore(value: 0)
        defer { releaseHung.signal() }
        let source = Source { call in
            if call >= 2 { _ = releaseHung.wait(timeout: .now() + .seconds(5)) }
        }
        let history = HomeClipboardHistory(pasteboard: source, readTimeout: .milliseconds(40))
        history.isEnabled = { true }
        source.copy(Board(text: "cached"))
        await history.recordIfAllowed(backgroundRead: true)
        #expect(history.log.entries.map(\.content) == [.text("cached")])

        source.copy(Board(text: "hung-provider"))
        let items = await history.recent(6)
        #expect(items.map(\.content) == [.text("cached")])
        #expect(!source.readOnMainThread)
        releaseHung.signal()
        await eventually { history.log.entries.first?.content == .text("hung-provider") }
    }

    /// Only "Always Allow" (or no pasteboard privacy) reads at activation; macOS's default asks
    /// once enforced, so it reads only with the Debug Settings opt-in.
    @Test func activationReadsOnlyWhereMacOSDoesNotAsk() {
        for access in [HomeClipboardAccess.noPrivacy, .alwaysAllow] {
            #expect(access.readsWithoutAsking(defaultReads: false) && access.readsWithoutAsking(defaultReads: true))
        }
        #expect(!HomeClipboardAccess.alwaysDeny.readsWithoutAsking(defaultReads: false))
        #expect(!HomeClipboardAccess.alwaysDeny.readsWithoutAsking(defaultReads: true))
        #expect(!HomeClipboardAccess.default.readsWithoutAsking(defaultReads: false))
        #expect(HomeClipboardAccess.default.readsWithoutAsking(defaultReads: true))
        #expect(HomeTunables.clipboardReadAtDefaultAccess.defaultValue == false)
    }

    // MARK: The menu

    @Test func theMenuLeadsWithAttachThenTheClipboard() {
        #expect(HomePlusMenuModel.sections(clipboard: []).sections == [[.attachFiles]])
        let entries = [HomeClipboardEntry(id: 2, content: .text("b")), HomeClipboardEntry(id: 1, content: .text("a"))]
        let model = HomePlusMenuModel.sections(clipboard: entries)
        #expect(model.sections == [[.attachFiles], entries.map { .clipboard($0) }])
        let menu = HomePlusMenu.make(model, thumbnail: { _ in nil }) { _ in }
        #expect(menu.items.map(\.title) == [HomeStrings.plusMenuAttachFiles, "", HomeStrings.plusMenuClipboard, "b", "a"])
        #expect(menu.items[1].isSeparatorItem)
    }

    @Test func aTextRowIsOneShortLine() {
        #expect(HomePlusMenuModel.snippet("one\n\n  two\tthree") == "one two three")
        let long = HomePlusMenuModel.snippet(String(repeating: "word ", count: 40), limit: 20)
        #expect(long.count <= 20 && long.hasSuffix("…") && !long.contains("\n"))
    }
}

/// A seeded generator, so a failing sequence repeats.
private nonisolated struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
