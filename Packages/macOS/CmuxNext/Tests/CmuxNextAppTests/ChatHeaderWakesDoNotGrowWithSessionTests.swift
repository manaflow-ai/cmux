import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextCloudPlace
import CmuxNextCompat
import Foundation
import Testing

/// The chat header's watch (``AgentChatHeaderWatch``) reads its chat's `place` (``CloudPlaceFlows/placeJSON``) and the app's
/// `evacuate` (``CloudPlaceDriver/evacuateJSON()``). One chat's change must wake that chat's header only, never every open
/// chat's: whole-dictionary reads (`views`, `modes`, `settled`) and store-wide counters (`startRevision`, `startsLanded`) woke
/// every header on each move step, each hybrid-start Show and each start read that landed, and each woken header started a
/// start read of its own whose landing woke every header again: up to N² header reads per Show in a 1,451-chat session.
/// Counted, never timed: the header reads one change costs at 200 chats and at 2,000 must be the same small number.
@MainActor @Suite(.serialized)
struct ChatHeaderWakesDoNotGrowWithSessionTests {
    /// The chat whose state changes; every other chat must stay asleep.
    nonisolated static let target = "s7"

    /// A fake Rust: each move step draws a new view, and the target's hybrid start names a new `sinceMs` on each read.
    nonisolated final class Core: @unchecked Sendable {
        private let lock = NSLock()
        private var counter = 0
        private func next() -> Int { lock.withLock { counter += 1; return counter } }

        func call(_ operation: String, _ request: Data) -> Data? {
            switch operation {
            case "cloud_move_place_reduce": return Data(#"{"flow":{"n":1},"next":"go"}"#.utf8)
            case "cloud_move_place_view": return Data(#"{"state":"moving","n":\#(next())}"#.utf8)
            case "cloud_hybrid_start":
                let ask = try? JSONSerialization.jsonObject(with: request) as? [String: Any]
                guard ask?["session"] as? String == ChatHeaderWakesDoNotGrowWithSessionTests.target else { return Data("{}".utf8) }
                return Data(#"{"start":{"cloud":"booting","sinceMs":\#(next())}}"#.utf8)
            default: return nil
            }
        }
    }

    /// A fake app with no chats to move; counts how often `evacuate` asked for its Cloud sessions.
    @MainActor final class Host: CloudPlaceHost {
        var cloudSessionReads = 0
        func placeChats() -> [CloudPlaceChat] { [] }
        func placeRun(_ chat: CloudPlaceChat, toCloud: Bool, machine: CloudPlaceMachine?, trigger: CloudPlaceFlows.Trigger, claims: CloudPlaceClaims) -> CloudPlaceRun { .refused("test") }
        func placeCloudSessions() -> [String] { cloudSessionReads += 1; return [] }
        func placeOwnFacts(_ session: String) -> (before: String?, machines: [CloudPlaceOwnMachine]) { (nil, []) }
        func placeOnTurnEnded(_ handler: @escaping @MainActor (String) -> Void) {}
        func placeIdentity() -> CloudPlaceIdentity? { nil }
        func placeIdentityChangedReason() -> String { "" }
        func placeVerdict() async -> Data? { nil }
        func placeShadow(_ line: String) {}
    }

    /// Each header's state reads and pushes, counted.
    @MainActor final class Counts {
        var reads: [String: Int] = [:]
        var pushes = 0
        var total: Int { reads.values.reduce(0, +) }
    }

    @MainActor struct Rig {
        let place: CloudPlaceFlows
        let driver: CloudPlaceDriver
        let host: Host
        let counts: Counts
        let watches: [AgentChatHeaderWatch]
        let folder: URL
    }

    /// `chats` open chats, each with its header's watch armed as the app wires it (AgentTabs+Header.swift), all reads landed.
    private static func rig(chats: Int) async throws -> Rig {
        let root = FileManager.default.temporaryDirectory.appending(path: "chat-header-wakes-\(UUID().uuidString)")
        let sessions = root.appending(path: "sessions"), folder = root.appending(path: "hybrid-start")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let core = Core()
        let place = CloudPlaceFlows(defaults: UserDefaults(suiteName: "ChatHeaderWakes.\(UUID().uuidString)")!, core: { core.call($0, $1) }, clock: { 1 })
        let host = Host()
        let driver = CloudPlaceDriver(place: place, host: host)
        let counts = Counts()
        let watches = (0..<chats).map { index in
            let session = "s\(index)"
            return AgentChatHeaderWatch(state: {
                counts.reads[session, default: 0] += 1
                var state = AgentPaneHeaderState()
                state.placeData = place.placeJSON(session: session, onCloud: false, cloudName: nil, starts: sessions)
                state.evacuateData = driver.evacuateJSON()
                return state
            }, push: { _ in counts.pushes += 1 })
        }
        for watch in watches { watch.read() }
        // Every header's first start read lands (off the main actor); then nothing is pending.
        for _ in 0..<2_000 where place.startsLanded < chats { try await Task.sleep(for: .milliseconds(5)) }
        try #require(place.startsLanded >= chats, "fixture: \(place.startsLanded) of \(chats) start reads landed")
        await drainMain()
        return Rig(place: place, driver: driver, host: host, counts: counts, watches: watches, folder: folder)
    }

    /// Lets the main actor run what is queued: a fixed number of yields.
    private static func drainMain() async {
        for _ in 0..<80 { await Task.yield() }
    }

    /// Waits for `condition` (an off-main read landing, a folder event): bounded, a count is never read from a time.
    private static func until(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<2_000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        await drainMain()
    }

    private static func reset(_ rig: Rig) {
        rig.counts.reads = [:]
        rig.counts.pushes = 0
    }

    private static func report(_ name: String, chats: Int, reads: Int, wakes: Int, rig: Rig) {
        print("[chat-header-wakes] \(name) chats=\(chats) headerReads=\(reads) trackingWakes=\(wakes) pushes=\(rig.counts.pushes) readers=\(rig.counts.reads.keys.sorted())")
    }

    /// One chat's move step wakes that chat's header only.
    @Test(arguments: [200, 2_000])
    func oneMoveStepWakesOneHeader(chats: Int) async throws {
        let rig = try await Self.rig(chats: chats)
        rig.place.begin(session: Self.target, toCloud: true, trigger: .person, from: "here", to: "there")
        await Self.drainMain()
        Self.reset(rig)
        let wakes = ObservationWakes()
        ObservationWakes.$current.withValue(wakes) { rig.place.step(Self.target, "boot") }
        await Self.drainMain()
        Self.report("move-step", chats: chats, reads: rig.counts.total, wakes: wakes.count, rig: rig)
        #expect(rig.counts.reads.keys.sorted() == [Self.target])
        #expect(rig.counts.total == 1)
        #expect(wakes.count == 1)
        #expect(rig.counts.pushes == 1)
        #expect(rig.host.cloudSessionReads == 1, "evacuate is made once for every header, not once per header")
    }

    /// One session's hybrid-start Show (its folder event) wakes that chat's header, and its start read landing wakes it once
    /// more: two wakes and two reads of that one header, at any session size. The landing runs in a task the change started,
    /// so ``ObservationWakes`` counts it with the change (whether it lands before or after the first drain).
    @Test(arguments: [200, 2_000])
    func oneShowWakesOneHeader(chats: Int) async throws {
        let rig = try await Self.rig(chats: chats)
        Self.reset(rig)
        let landed = rig.place.startsLanded
        let wakes = ObservationWakes()
        ObservationWakes.$current.withValue(wakes) { rig.place.startsChanged([Self.target]) }
        try await Self.until { rig.place.startsLanded > landed }
        Self.report("show-event+landing", chats: chats, reads: rig.counts.total, wakes: wakes.count, rig: rig)
        #expect(rig.place.startsLanded == landed + 1, "only the woken header asked for its start again")
        #expect(rig.counts.reads.keys.sorted() == [Self.target])
        #expect(rig.counts.total == 2, "the Show wakes its own header, the read that landed wakes it once more, no other")
        #expect(wakes.count == 2)
    }

    /// A real Show rename into the drivers' folder names its session: the folder event wakes that chat's header only.
    @Test(arguments: [200, 2_000])
    func aShowFileWakesOneHeader(chats: Int) async throws {
        let rig = try await Self.rig(chats: chats)
        Self.reset(rig)
        let landed = rig.place.startsLanded
        let line = Data(#"{"show":{"cloud":"booting","session":"\#(Self.target)","at":5}}"#.utf8)
        let staged = rig.folder.appending(path: ".\(Self.target).show.tmp")
        try line.write(to: staged)
        // The driver replaces `<session>.show` by a rename (cmux-cloud-start-core `hybrid_show`).
        try #require(rename(staged.path, rig.folder.appending(path: "\(Self.target).show").path) == 0)
        try await Self.until { rig.place.startsLanded > landed }
        Self.report("show-file", chats: chats, reads: rig.counts.total, wakes: 0, rig: rig)
        #expect(rig.counts.reads.keys.sorted() == [Self.target])
        #expect(rig.counts.total == 2)
        #expect(rig.place.startsLanded == landed + 1)
    }

    /// A page read while the header's registration is armed arms no other: reads never add watchers.
    @Test func pageReadsArmNoWatchers() async throws {
        let rig = try await Self.rig(chats: 20)
        let watch = rig.watches[7]
        let before = watch.armings
        for _ in 0..<50 { watch.read() }
        #expect(watch.armings == before)
        rig.place.begin(session: Self.target, toCloud: true, trigger: .person, from: "here", to: "there")
        await Self.drainMain()
        #expect(watch.armings == before + 1, "a change re-arms once")
    }

    /// A mode set for one chat, and a move's landing settling, wake that chat's header only.
    @Test func oneModeWakesOneHeader() async throws {
        let rig = try await Self.rig(chats: 200)
        Self.reset(rig)
        rig.place.setMode("cloud", of: Self.target)
        await Self.drainMain()
        #expect(rig.counts.reads.keys.sorted() == [Self.target])
        rig.place.setMode("cloud", of: Self.target) // the same mode: nobody
        await Self.drainMain()
        #expect(rig.counts.total == 1)
    }
}
