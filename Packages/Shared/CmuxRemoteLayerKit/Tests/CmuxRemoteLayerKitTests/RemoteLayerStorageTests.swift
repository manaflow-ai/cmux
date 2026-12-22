import AppKit
@testable import CmuxRemoteLayerKit
import CmuxRemoteLayerWire
import SwiftUI
import Testing

/// The helper's side of storage: values are there at once, go out together, and a refused write is undone.
@MainActor @Suite(.serialized)
struct RemoteLayerStorageTests {
    typealias Message = RemoteLayerMessage

    /// Storage connected to a recorder, holding `values`.
    static func connected(_ values: [String: CmuxJSON] = [:], scope: Message.StorageScope = .instance)
        -> (RemoteLayerStorage, () -> [Message.StorageSet]) {
        let storage = RemoteLayerStorage(scope: scope)
        final class Box { var sets: [Message.StorageSet] = [] }
        let box = Box()
        storage.connect { if case .storageSet(let set) = $0 { box.sets.append(set) } }
        storage.load(.init(values: values, directory: "/tmp/cmux-storage-test"), owner: "tab_a")
        return (storage, { box.sets })
    }

    static func turn() async {
        await withCheckedContinuation { done in RunLoop.main.perform(inModes: [.common]) { done.resume() } }
    }

    @Test func aTurnsWritesGoTogetherAndTheNextWaitForTheAnswer() async {
        let (storage, sets) = Self.connected(["count": 1])
        #expect(storage.isPersistent && storage["count"] == 1 && storage.directory.path == "/tmp/cmux-storage-test")
        storage["count"] = 2
        storage["count"] = 3
        storage["name"] = "x"
        #expect(storage["count"] == 3)
        #expect(sets().isEmpty)
        await Self.turn()
        #expect(sets() == [.init(id: 1, scope: .instance, changes: ["count": 3, "name": "x"])])
        storage["count"] = 4
        await Self.turn()
        storage["count"] = 5
        await Self.turn()
        #expect(sets().count == 1)
        #expect(storage.handle(.storageResult(.init(id: 1, scope: .instance))))
        #expect(sets().last == .init(id: 2, scope: .instance, changes: ["count": 5]))
        // The same value again is no write; the other scope's messages are not its own.
        _ = storage.handle(.storageResult(.init(id: 2, scope: .instance)))
        storage["count"] = 5
        await Self.turn()
        #expect(sets().count == 2)
        #expect(!storage.handle(.storageResult(.init(id: 2, scope: .shared))))
    }

    @Test func aRefusedWriteIsUndoneButNotWhatWasWrittenSince() async {
        let (storage, sets) = Self.connected(["a": 1, "b": 1])
        var changes: [Set<String>] = []
        var errors: [String] = []
        let reader = NSObject()
        storage.observe(reader) { changes.append($0) }
        storage.onError = { errors.append($0.code) }
        storage["a"] = 2
        storage["b"] = 2
        await Self.turn()
        storage["b"] = 3
        _ = storage.handle(.storageResult(.init(id: 1, scope: .instance, code: "storage_failed", message: "no")))
        #expect(storage["a"] == 1 && storage["b"] == 3)
        #expect(changes == [["a"], ["b"], ["b"], ["a"]] && errors == ["storage_failed"])
        #expect(sets().last?.changes == ["b": 3])
    }

    @Test func pastItsLimitsNothingChanges() {
        let (storage, _) = Self.connected()
        var errors: [String] = []
        storage.onError = { errors.append($0.code) }
        let large = CmuxJSON.string(String(repeating: "x", count: 60 * 1024))
        for index in 0..<4 { storage["k\(index)"] = large }
        storage["k4"] = large
        storage["big"] = .string(String(repeating: "x", count: 65 * 1024))
        storage[""] = 1
        storage.set(Double.infinity, for: "inf")
        #expect(errors == ["storage_full", "value_too_large", "key_invalid", "value_invalid"])
        #expect(storage.keys == ["k0", "k1", "k2", "k3"])
        storage["k0"] = nil
        storage["k4"] = large
        #expect(storage.keys == ["k1", "k2", "k3", "k4"])
    }

    @Test func quittingSendsWhatIsLeftBehindAnUnansweredWrite() async {
        let (storage, sets) = Self.connected()
        storage["a"] = 1
        await Self.turn()
        storage["a"] = 2
        storage.flush()
        #expect(sets().map(\.changes) == [["a": 1], ["a": 2]])
    }

    @Test func anotherProcesssChangeArrivesAndMineWins() {
        let (storage, _) = Self.connected(["theme": "light"], scope: .shared)
        var changes: [Set<String>] = []
        let reader = NSObject()
        storage.observe(reader) { changes.append($0) }
        storage["mine"] = 1
        _ = storage.handle(.storageChanged(.init(scope: .shared, changes: ["theme": "dark", "mine": 9])))
        #expect(storage["theme"] == "dark" && storage["mine"] == 1)
        #expect(changes == [["mine"], ["theme"]])
        _ = storage.handle(.storageChanged(.init(scope: .shared, changes: ["theme": nil])))
        #expect(storage["theme"] == nil)
        storage.unobserve(reader)
        storage["mine"] = 2
        #expect(changes.count == 3)
    }

    @Test func withoutACmuxThatKeepsItItWorksInMemory() async {
        let storage = RemoteLayerStorage(scope: .instance)
        var sent = 0
        storage.connect { _ in sent += 1 }
        storage["a"] = 1  // before cmux said anything
        storage.load(nil)
        storage["b"] = 2
        await Self.turn()
        #expect(storage["a"] == 1 && storage["b"] == 2 && sent == 0)
        #expect(!storage.isPersistent && storage.temporaryReason == "unavailable")
        #expect(FileManager.default.fileExists(atPath: storage.directory.path))
        try? FileManager.default.removeItem(at: storage.directory)
    }

    /// cmux's daemon came back after the helper started: what cmux holds wins, and what it has no value for is saved.
    @Test func storageThatOpensLateKeepsWhatCmuxHolds() async {
        let storage = RemoteLayerStorage(scope: .shared)
        var sent: [Message] = []
        storage.connect { sent.append($0) }
        storage.load(.init(persistent: false, reason: "unavailable"))
        storage["font"] = 12
        storage["recent"] = "a"
        await Self.turn()
        #expect(sent.isEmpty)
        storage.load(.init(values: ["font": 15]))
        #expect(storage.isPersistent && storage["font"] == 15 && storage["recent"] == "a")
        #expect(sent == [.storageSet(.init(id: 1, scope: .shared, changes: ["recent": "a"]))])
    }

    /// What a listening helper sent as one cmux ended it is not sent again over what the next one holds.
    @Test func lastWritesAreNotRepeatedToTheNextCmux() {
        let (storage, sets) = Self.connected(["a": 1], scope: .shared)
        storage["a"] = 2
        storage.finish()
        #expect(sets().map(\.changes) == [["a": 2]])
        storage.disconnect()
        var sent: [Message] = []
        storage.connect { sent.append($0) }
        storage.load(.init(values: ["a": 3]), owner: "tab_a")
        #expect(storage["a"] == 3 && sent.isEmpty)
    }

    /// A single-view helper's pane outlives its connection, and the next one may be another tab.
    @Test func aPaneThatBecomesAnotherTabTakesNothingAlong() {
        let (storage, _) = Self.connected(["a": 1])
        storage["b"] = 2
        storage.disconnect()
        var sent: [Message] = []
        storage.connect { sent.append($0) }
        storage.load(.init(values: ["a": 7]), owner: "tab_b")
        #expect(storage["a"] == 7 && storage["b"] == nil && sent.isEmpty)
        // The same tab again: what it did not get to send goes now.
        storage["c"] = 3
        storage.disconnect()
        storage.connect { sent.append($0) }
        storage.load(.init(values: ["a": 7]), owner: "tab_b")
        #expect(storage["c"] == 3 && sent.count == 1)
    }

    @Test func codableValuesReadBackAndAnotherShapeReadsAsNone() {
        struct Note: Codable, Equatable { var text: String; var pinned: Bool }
        let (storage, _) = Self.connected()
        storage.set(Note(text: "hi", pinned: true), for: "note")
        #expect(storage.value(Note.self, for: "note") == Note(text: "hi", pinned: true))
        #expect(storage.value(Int.self, for: "note") == nil)
        storage.set(Note?.none, for: "note")
        #expect(storage.keys.isEmpty)
    }

    @Test func aFactorysSurfaceHasItsTabAndValuesFromTheStart() {
        _ = NSApplication.shared
        let look = Message.Appearance(dark: true, background: "#111111", foreground: "#eeeeee", accent: "#aa1177")
        let shared = RemoteLayerStorage(scope: .shared)
        func open(_ tab: String?, _ count: CmuxJSON) -> RemoteLayerSurface {
            let open = Message.SurfaceOpen(id: UUID().uuidString, geometry: .init(width: 9, height: 9, screenX: 0, screenY: 0, scale: 1), appearance: look,
                                           focus: .init(focused: false), instance: tab, link: tab.map { "cmux://tab/\($0)" },
                                           storage: tab == nil ? nil : .init(values: ["count": count]))
            let surface = RemoteLayerSurface(view: NSView(), open: open)
            #expect(surface.storage["count"] == tab.map { _ in count })
            surface.opened(open, shared: shared)
            #expect(surface.shared.storage === shared)
            return surface
        }
        let (one, two, none) = (open("tab_1", 1), open("tab_2", 2), open(nil, 0))
        #expect(one.instance == "tab_1" && one.link?.absoluteString == "cmux://tab/tab_1")
        #expect(two.storage["count"] == 2 && one.storage !== two.storage)
        #expect(none.instance == nil && none.link == nil && none.storage.isLoaded && !none.storage.isPersistent)
        for surface in [one, two, none] { surface.close() }
    }

    /// A factory that does not hand its `open` on: the values are there as it returns, and a default its view wrote
    /// meanwhile never replaces a saved one.
    @Test func aSurfaceMadeWithoutItsOpenGetsItsValuesAsTheFactoryReturns() {
        _ = NSApplication.shared
        let open = Message.SurfaceOpen(id: "s", geometry: .init(width: 9, height: 9, screenX: 0, screenY: 0, scale: 1),
                                       appearance: .init(dark: true, background: "#111111", foreground: "#eeeeee", accent: "#aa1177"),
                                       focus: .init(focused: false), instance: "tab_1", link: "cmux://tab/tab_1", storage: .init(values: ["count": 4]))
        let surface = RemoteLayerSurface(view: NSView())
        surface.storage["count"] = 0
        surface.storage["zoom"] = 1
        surface.opened(open, shared: RemoteLayerStorage(scope: .shared))
        #expect(surface.instance == "tab_1" && surface.storage["count"] == 4 && surface.storage["zoom"] == 1)
        var sent: [Message] = []
        surface.bind { sent.append($0) }
        surface.storage.flush()
        let saved: [[String: CmuxJSON]] = sent.compactMap { if case .storageSet(let set) = $0 { set.changes } else { nil } }
        #expect(saved == [["zoom": 1]])
        surface.close()
    }

    private struct Counter: View {
        final class Shown {
            var count: Int?, step: Int?
            func now(_ count: Int, _ step: Int) { (self.count, self.step) = (count, step) }
        }
        let shown: Shown
        @CmuxStorage("count") private var count = 0
        @CmuxStorage("step", scope: .shared) private var step = 1

        var body: some View {
            let _ = shown.now(count, step)
            Button("Count \(count)") { count += step }
        }
    }

    /// The scaffold every agent starts from: a SwiftUI view of `@CmuxStorage` values in a surface of its own per tab.
    @Test func swiftUIViewsShowAndFollowTheirTabsValues() async throws {
        _ = NSApplication.shared
        let helper = RemoteLayerStorage(scope: .shared)
        helper.load(.init(values: ["step": 5]))
        func tab(_ id: String, count: CmuxJSON?) -> (RemoteLayerSurface, Counter.Shown) {
            let shown = Counter.Shown()
            let surface = RemoteLayerSurface(rootView: Counter(shown: shown))
            surface.opened(.init(id: id, geometry: .init(width: 200, height: 80, screenX: 0, screenY: 0, scale: 1),
                                 appearance: .init(dark: true, background: "#111111", foreground: "#eeeeee", accent: "#aa1177"),
                                 focus: .init(focused: false), instance: "tab_\(id)", link: "cmux://tab/tab_\(id)",
                                 storage: .init(values: count.map { ["count": $0] } ?? [:])), shared: helper)
            surface.view.layoutSubtreeIfNeeded()
            return (surface, shown)
        }
        let (one, first) = tab("one", count: 7), (two, second) = tab("two", count: nil)
        #expect(first.count == 7 && first.step == 5)
        #expect(second.count == 0 && second.step == 5)
        two.storage["count"] = 3
        helper["step"] = 2
        let limit = ContinuousClock.now + .seconds(5)
        while first.step != 2 || second.step != 2 || second.count != 3, ContinuousClock.now < limit { // test: bounded wait
            for surface in [one, two] { surface.view.layoutSubtreeIfNeeded() }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(first.count == 7 && first.step == 2)
        #expect(second.count == 3 && second.step == 2)
        for surface in [one, two] { surface.close() }
    }

    /// A SwiftUI helper made with its root view alone: its one pane keeps values as a tab of a factory does, and its
    /// links leave from that pane.
    @Test func aOneViewSwiftUIHelperKeepsValuesAndOpensLinks() throws {
        let shown = Counter.Shown()
        let helper = RemoteLayerHelper(name: "test", rootView: Counter(shown: shown))
        let pane = try #require(helper.pane)
        #expect(pane.view === helper.view)
        helper.storage.load(.init(values: ["step": 4]))
        pane.load(.init(scope: .instance, contents: .init(values: ["count": 9]), instance: "tab_one", link: "cmux://tab/tab_one"))
        pane.view.layoutSubtreeIfNeeded()
        #expect(shown.count == 9 && shown.step == 4)
        #expect(pane.link?.absoluteString == "cmux://tab/tab_one")
        var links: [Message] = []
        pane.bind { if $0.type == "link.open" { links.append($0) } }
        helper.cmuxOpensLinks = true
        pane.open(try #require(URL(string: "https://cmux.com/docs")))
        #expect(links == [.openLink(.init(url: "https://cmux.com/docs"))])
        pane.close()
    }

    /// `quit` ends the helper only once its last writes are sent, those its `onWillQuit` made included.
    @Test func quittingSavesWhatOnWillQuitWrote() async throws {
        var pair: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let helper = RemoteLayerHelper(name: "test") { _, _ in RemoteLayerSurface(view: NSView()) }
        helper.onWillQuit = { [weak helper] in helper?.storage["closed"] = true }
        var messages: [Message] = []
        var closed = false
        let host = RemoteLayerMainChannel(fd: pair[1], label: "test", onMessage: { messages.append($0) }, onClose: { _ in closed = true })
        helper.connect(fd: pair[0], exitWhenClosed: false)
        host.send(.storage(.init(scope: .shared, contents: .init(values: ["theme": "dark"]))))
        host.send(.quit)
        let limit = ContinuousClock.now + .seconds(5)
        while !closed, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) } // test: bounded wait
        guard case .ready(let ready)? = messages.first else { Issue.record("no ready"); return }
        #expect(ready.storage == true)
        #expect(messages.last == .storageSet(.init(id: 1, scope: .shared, changes: ["closed": true])))
    }
}
