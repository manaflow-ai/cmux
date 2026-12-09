import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The chat's render seed beside its drawn copy (``AgentPaneChatSnapshots``, chatSnapshot/dataSeed.ts): kept
/// with the copy or its miss, served to the chat's next document as `__cmuxRestoredSnapshot` when Rust's
/// verdict on its header says it draws (cmux-layout-cache seed.rs), else with the reason (Leo, 2026-12-09:
/// "is there a way to carry that over + have it be mildly interactable even as stuff comes in?").
@Suite(.serialized)
@MainActor
struct ChatRenderSeedStoreTests {
    private static func withDisk(_ body: (AgentPaneTailDisk) async throws -> Void) async rethrows {
        let store = AgentPaneTailCache.shared.snapshots
        let cache = AgentPaneTailCache.shared
        cache.resume()
        let disk = AgentPaneTailDisk(directory: FileManager.default.temporaryDirectory.appending(path: "chat-seeds-\(UUID().uuidString)"),
                                     files: 3, bytes: AgentPaneChatSnapshots.bytes, accepts: { AgentPaneChatSnapshots.holds($0) })
        let before = store.disk
        store.disk = disk
        defer {
            store.disk = before
            cache.resume()
            try? FileManager.default.removeItem(at: disk.directory)
        }
        try await body(disk)
    }

    private static func seed(session: String, rows: Int = 2, format: Double = 1, anchorIn: Bool = true) -> JSONValue {
        .object([
            "header": .object([
                "format": .number(format), "session_id": .string(session), "protocol_version": .number(1),
                "rows": .number(Double(rows)), "bytes": .number(120), "anchor_row_id": .string("r1"),
                "anchor_in_rows": .bool(anchorIn), "saved_at_ms": .number(1),
            ]),
            "snapshot": .string("{\"type\":\"snapshot\",\"rows\":[]}"),
            "anchor": .object(["rowId": .string("r1"), "offset": .number(4)]),
            "layout": .array([]),
        ])
    }

    private static func put(_ session: String, html: String?, miss: String? = nil, seed: JSONValue?) async throws {
        var params: [String: JSONValue] = ["sessionId": .string(session), "v": .number(1), "width": .number(800)]
        if let html { params["html"] = .string(html) }
        if let miss { params["miss"] = .string(miss) }
        if let seed { params["seed"] = seed }
        _ = try await AgentPaneTailCache.shared.snapshots.reply("chat.snapshot.put", params: .object(params),
                                                                op: "cmux.agent.chat.snapshot.put", allowed: true,
                                                                pageGeneration: AgentPaneTailCache.shared.generation)
    }

    private static func served(_ session: String) async -> String {
        let data = await AgentPaneTailCache.shared.snapshots.script(for: session, allowed: true, themeKey: "t")
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Written with the copy, read back from disk and served whole, under Rust's verdict.
    @Test func aSeedRoundTripsAndIsServed() async throws {
        try await Self.withDisk { disk in
            try await Self.put("s-1", html: "<main>chat</main>", seed: Self.seed(session: "s-1"))
            await disk.settled()
            let script = await Self.served("s-1")
            #expect(script.contains(";self.__cmuxRestoredSnapshot={"))
            #expect(script.contains("\"session_id\":\"s-1\""))
            #expect(script.contains("\"anchor\":{"))
            #expect(!script.contains("__cmuxRestoredSnapshotWhy"))
            #expect(script.hasSuffix("self.__cmuxChatSnapshotBoot?.();"))
        }
    }

    /// A chat whose copy could not be written still keeps and serves its seed.
    @Test func aMissKeepsItsSeed() async throws {
        try await Self.withDisk { disk in
            try await Self.put("s-2", html: nil, miss: "too large", seed: Self.seed(session: "s-2"))
            await disk.settled()
            #expect(await Self.served("s-2").contains(";self.__cmuxRestoredSnapshot={"))
        }
    }

    /// Rust refuses a seed of another chat, another format, or with its place outside its rows: none is
    /// served, the reason is, and the drawn copy stays the path.
    @Test func aRefusedSeedServesItsReason() async throws {
        try await Self.withDisk { disk in
            try await Self.put("s-3", html: "<main>c</main>", seed: Self.seed(session: "other"))
            try await Self.put("s-4", html: "<main>c</main>", seed: Self.seed(session: "s-4", format: 2))
            try await Self.put("s-5", html: "<main>c</main>", seed: Self.seed(session: "s-5", anchorIn: false))
            try await Self.put("s-6", html: "<main>c</main>", seed: Self.seed(session: "s-6", rows: 0))
            await disk.settled()
            for (session, why) in [("s-3", "other_session"), ("s-4", "format"), ("s-5", "anchor_missing"), ("s-6", "empty")] {
                let script = await Self.served(session)
                #expect(script.contains(";self.__cmuxRestoredSnapshot=null;self.__cmuxRestoredSnapshotWhy=\"\(why)\""), "\(session)")
                #expect(script.contains("<main>c</main>"))
            }
        }
    }

    /// A copy written with no seed serves no seed global at all: the page opens as it did before seeds.
    @Test func noSeedNoGlobal() async throws {
        try await Self.withDisk { disk in
            try await Self.put("s-7", html: "<main>c</main>", seed: nil)
            await disk.settled()
            #expect(!(await Self.served("s-7")).contains("__cmuxRestoredSnapshot"))
        }
    }
}
