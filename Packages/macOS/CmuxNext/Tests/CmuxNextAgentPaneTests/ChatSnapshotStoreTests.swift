import CmuxNextDesign
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The chats' drawn copies (``AgentPaneChatSnapshots``): what a chat's page last drew is kept on
/// disk and served to the chat's next document as `__snapshot/chat.js`, which draws it before its
/// bundle runs (Leo, 2026-11-07: "we need to make these after-restart things load a lot faster").
/// Kept as the tails are: never for an incognito chat, forgotten with the chat, cleared on sign-out.
@Suite(.serialized)
@MainActor
struct ChatSnapshotStoreTests {
    private static func withDisk(_ body: (AgentPaneTailDisk) async throws -> Void) async rethrows {
        let store = AgentPaneTailCache.shared.snapshots
        let cache = AgentPaneTailCache.shared
        cache.resume()
        let disk = AgentPaneTailDisk(directory: FileManager.default.temporaryDirectory.appending(path: "chat-snapshots-\(UUID().uuidString)"),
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

    @discardableResult
    private static func put(_ session: String, html: String?, allowed: Bool = true, savedAt: Double? = nil) async throws -> JSONValue {
        var params: [String: JSONValue] = ["sessionId": .string(session), "v": .number(1), "width": .number(800)]
        if let html { params["html"] = .string(html) }
        if let savedAt { params["savedAt"] = .number(savedAt) }
        return try await AgentPaneTailCache.shared.snapshots.reply("chat.snapshot.put", params: .object(params), op: "cmux.agent.chat.snapshot.put",
                                                          allowed: allowed, pageGeneration: AgentPaneTailCache.shared.generation)
    }

    private static func get(_ session: String, allowed: Bool = true) async throws -> JSONValue {
        try await AgentPaneTailCache.shared.snapshots.reply("chat.snapshot.get", params: .object(["sessionId": .string(session)]),
                                                      op: "cmux.agent.chat.snapshot.get", allowed: allowed,
                                                      pageGeneration: AgentPaneTailCache.shared.generation)
    }

    /// A page's copy is kept for the next launch and read back as the page wrote it, without its session id.
    @Test func aWrittenCopyIsReadBack() async throws {
        try await Self.withDisk { disk in
            try await Self.put("s-1", html: "<main id=\"root\">hi</main>")
            await disk.settled()
            let kept = try await Self.get("s-1")
            #expect(kept["html"]?.stringValue == "<main id=\"root\">hi</main>")
            #expect(kept["width"]?.doubleValue == 800)
            #expect(kept["sessionId"] == nil)
        }
    }

    /// Two pages of one chat: a copy captured before the one kept is dropped, whichever arrives last.
    @Test func anOlderCaptureNeverReplacesANewerOne() async throws {
        try await Self.withDisk { disk in
            let newer = try await Self.put("s-10", html: "<main>newer</main>", savedAt: 2_000)
            #expect(newer["kept"] == .bool(true))
            let older = try await Self.put("s-10", html: "<main>older</main>", savedAt: 1_000)
            #expect(older["kept"] == .bool(false))
            await disk.settled()
            #expect(try await Self.get("s-10")["html"]?.stringValue == "<main>newer</main>")
            try await Self.put("s-10", html: "<main>newest</main>", savedAt: 3_000)
            await disk.settled()
            #expect(try await Self.get("s-10")["html"]?.stringValue == "<main>newest</main>")
        }
    }

    /// A forgotten chat (purged) stays forgotten: a copy captured before the forget and arriving
    /// after it is not kept, and a copy captured after it is.
    @Test func aCopyCapturedBeforeAForgetIsNotKept() async throws {
        try await Self.withDisk { disk in
            try await Self.put("s-11", html: "<main>shown</main>", savedAt: 1_000)
            try await Self.put("s-11", html: nil, savedAt: 3_000)
            let late = try await Self.put("s-11", html: "<main>purged</main>", savedAt: 2_000)
            #expect(late["kept"] == .bool(false))
            await disk.settled()
            #expect(try await Self.get("s-11") == .null)
            #expect(await disk.read("s-11") == nil)
            try await Self.put("s-11", html: "<main>after</main>", savedAt: 4_000)
            await disk.settled()
            #expect(try await Self.get("s-11")["html"]?.stringValue == "<main>after</main>")
        }
    }

    /// A put with no markup forgets the chat's copy (the page forgot the chat, or its window grew too large).
    @Test func aPutWithoutMarkupForgetsIt() async throws {
        try await Self.withDisk { disk in
            try await Self.put("s-4", html: "<main>a</main>")
            try await Self.put("s-4", html: nil)
            await disk.settled()
            #expect(try await Self.get("s-4") == .null)
        }
    }

    /// Sign-out clears the copies with the tails, and a page from before it writes nothing after.
    @Test func signOutClearsThem() async throws {
        try await Self.withDisk { disk in
            try await Self.put("s-5", html: "<main>a</main>")
            await disk.settled()
            let stale = AgentPaneTailCache.shared.generation
            AgentPaneTailCache.shared.clear()
            await disk.settled()
            AgentPaneTailCache.shared.resume()
            #expect(try await Self.get("s-5") == .null)
            _ = try await AgentPaneTailCache.shared.snapshots.reply("chat.snapshot.put",
                                                              params: .object(["sessionId": .string("s-5"), "v": .number(1), "html": .string("<main>old</main>")]),
                                                              op: "cmux.agent.chat.snapshot.put", allowed: true, pageGeneration: stale)
            await disk.settled()
            #expect(await disk.read("s-5") == nil)
        }
    }

    /// The theme event carries a key of what it sets, the same for the same theme, which a copy is drawn under.
    @Test func theThemeEventCarriesAStableKey() throws {
        let tokens = ThemeTokens.unresolved
        let first = try #require(AgentPageEvent.theme(tokens, surface: .agentPane))
        let again = try #require(AgentPageEvent.theme(tokens, surface: .agentPane))
        let key = try #require(first.value["key"]?.stringValue)
        #expect(key.count == 32)
        #expect(again.value["key"]?.stringValue == key)
    }

}
