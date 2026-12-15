import CmuxNextPages
import CmuxNextSettings
import CmuxNextWakeups
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Relaunch settle speed: prefetching recent chat tails and companion chat snapshots off the main
/// thread lets `AgentPageResources.readyResource` serve `__snapshot/chat.js` synchronously on Turn 0
/// with zero disk wait or Task hop, while honoring sign-out isolation and fresher in-memory writes.
@Suite(.serialized)
@MainActor
struct AgentPaneChatSnapshotsPrewarmTests {
    private static func makeTail(sessionId: String, seq: Int = 1) -> JSONValue {
        .object([
            "summary": .object(["sessionId": .string(sessionId)]),
            "events": .array([.object(["seq": .number(Double(seq)), "sessionId": .string(sessionId)])]),
        ])
    }

    private static func makeSnapshot(html: String, savedAt: Double = 1000) -> JSONValue {
        .object([
            "v": .number(1),
            "html": .string(html),
            "width": .number(800),
            "height": .number(600),
            "theme": .string("dark"),
            "savedAt": .number(savedAt),
            "root": .object([:]),
            "body": .object([:]),
            "sheets": .array([]),
            "styles": .array([]),
        ])
    }

    private func withTempState(_ body: (URL, AgentPaneTailDisk, AgentPaneTailDisk) async throws -> Void) async throws {
        let state = FileManager.default.temporaryDirectory.appending(path: "cmux-snap-prewarm-\(UUID().uuidString)", directoryHint: .isDirectory)
        let tailsDir = state.appending(path: "agent-chat-tails", directoryHint: .isDirectory)
        let snapsDir = state.appending(path: "agent-chat-snapshots", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tailsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: snapsDir, withIntermediateDirectories: true)

        let cache = AgentPaneTailCache.shared
        let prevTailDisk = cache.disk
        let prevSnapDisk = cache.snapshots.disk
        let prevAccepts = cache.acceptsTails

        let tailDisk = AgentPaneTailDisk(directory: tailsDir, bytes: AgentPaneTailCache.bytes,
                                         accepts: { AgentPaneTailCache.holds($0) })
        let snapDisk = AgentPaneTailDisk(directory: snapsDir, bytes: AgentPaneChatSnapshots.bytes, qos: .userInitiated,
                                         accepts: { AgentPaneChatSnapshots.holds($0) })
        cache.resume()
        cache.disk = tailDisk
        cache.snapshots.disk = snapDisk
        defer {
            cache.disk = prevTailDisk
            cache.snapshots.disk = prevSnapDisk
            if !prevAccepts { cache.clear() }
            try? FileManager.default.removeItem(at: state)
        }
        try await body(state, tailDisk, snapDisk)
    }

    @Test func prewarmServesSnapshotSynchronouslyInReadyResource() async throws {
        try await withTempState { state, tailDisk, snapDisk in
            let session = "relaunch-chat-\(UUID().uuidString)"
            // Write tail and companion snapshot directly to disk (simulating previous run before Restart to Update)
            // without populating the in-memory caches.
            tailDisk.write(Self.makeTail(sessionId: session, seq: 5), for: session)
            snapDisk.write(Self.makeSnapshot(html: "<div class=\"acpmux-row\">cached reply</div>"), for: session)
            await tailDisk.settled()
            await snapDisk.settled()
            #expect(AgentPaneTailCache.shared.tail(for: session) == nil)
            #expect(AgentPaneTailCache.shared.snapshots.cachedSnapshot(for: session) == nil)

            // Cold (before prewarm): `readyResource` misses synchronously because the async Task has not read disk yet.
            let coldResources = AgentPageResources(session: { session }, allowed: { true }, libraries: nil)
            let req = PageResourceRequest(prefix: AgentPaneChatSnapshots.prefix, path: ["chat.js"])
            #expect(coldResources.readyResource(for: req) == nil, "cold launch without prewarm should miss synchronous readyResource")

            // Warm via `prewarmRecentFromDisk()`: loads both tail and companion snapshot off main thread.
            await AgentPaneTailCache.shared.prewarmRecentFromDisk(limit: 24)?.value
            #expect(AgentPaneTailCache.shared.tail(for: session) != nil)
            #expect(AgentPaneTailCache.shared.snapshots.cachedSnapshot(for: session) != nil)

            // Warm `AgentPageResources` serves `__snapshot/chat.js` synchronously on Turn 0 with zero Task hop.
            let warmResources = AgentPageResources(session: { session }, allowed: { true }, libraries: nil)
            let ready = try #require(warmResources.readyResource(for: req),
                                     "prewarmed chat snapshot must answer readyResource synchronously without waiting on disk")
            let text = String(decoding: ready.data, as: UTF8.self)
            #expect(text.contains("cached reply"))

            // Also verify `prefetchAtLaunch(state:on:)` populates memory from `main` before disk is wired.
            let session2 = "relaunch-main-\(UUID().uuidString)"
            tailDisk.write(Self.makeTail(sessionId: session2, seq: 9), for: session2)
            snapDisk.write(Self.makeSnapshot(html: "<div class=\"acpmux-row\">main prefetched</div>"), for: session2)
            await tailDisk.settled()
            await snapDisk.settled()
            let work = BackgroundWork()
            AgentPaneTailCache.shared.prefetchAtLaunch(state: state, on: work, limit: 24, snapshotLimit: 12)
            let deadline = ContinuousClock.now + .seconds(5)
            while AgentPaneTailCache.shared.snapshots.cachedSnapshot(for: session2) == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(AgentPaneTailCache.shared.tail(for: session2) != nil)
            #expect(AgentPaneTailCache.shared.snapshots.cachedSnapshot(for: session2)?["html"]?.stringValue == "<div class=\"acpmux-row\">main prefetched</div>")
        }
    }

    @Test func prewarmDoesNotOverwriteFresherInMemoryWriteOrSurviveSignOut() async throws {
        try await withTempState { _, _, snapDisk in
            let session = "relaunch-chat-fresh-\(UUID().uuidString)"
            snapDisk.write(Self.makeSnapshot(html: "<div>stale</div>", savedAt: 100), for: session)
            await snapDisk.settled()

            // A fresher in-memory write arrives before prewarm runs: prewarm must preserve it.
            let newer = Self.makeSnapshot(html: "<div>fresh</div>", savedAt: 200)
            AgentPaneTailCache.shared.snapshots.remember(newer, for: session)
            await AgentPaneTailCache.shared.snapshots.prewarm(sessions: [session])?.value
            #expect(AgentPaneTailCache.shared.snapshots.cachedSnapshot(for: session)?["html"]?.stringValue == "<div>fresh</div>")

            // Sign-out clears memory and refuses further prewarm until resumed.
            AgentPaneTailCache.shared.clear()
            #expect(AgentPaneTailCache.shared.snapshots.cachedSnapshot(for: session) == nil)
            #expect(AgentPaneTailCache.shared.snapshots.prewarm(sessions: [session]) == nil)
            AgentPaneTailCache.shared.resume()
        }
    }
}
