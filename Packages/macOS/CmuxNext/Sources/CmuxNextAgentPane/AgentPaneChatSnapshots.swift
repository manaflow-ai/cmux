import struct CmuxNextControl.LaunchMarkSink
import CmuxNextDesign
import CmuxNextPages
import os
public import CmuxNextSettings
public import Foundation

/// What each agent chat's page last drew, as markup: the next document of that chat draws it in its
/// first frame, before its bundle runs, so a chat after a relaunch shows what it showed instead of
/// an empty pane and then a split reveal (Leo, 2026-11-07: "we need to make these after-restart
/// things load a lot faster"). The page writes it (`chat.snapshot.put`,
/// webviews/src/agent-session/acpmux/chatSnapshot), the page view's resources serve it to the next
/// document as `__snapshot/chat.js` (``AgentPageResources``), and the page draws and replaces it.
/// This is storage and serving only; the shape is the page's, kept opaque.
///
/// Kept as the chat tails are, beside them (``AgentPaneTailCache``): a disk of its own,
/// `agent-chat-snapshots` next to `agent-chat-tails`, files of at most ``bytes`` each within the
/// disk's byte budget (``AgentPaneTailDisk/totalBytes``), so a small chat keeps its copy too,
/// saved and read off the main thread, owned by the app's state files so a quit awaits the saves.
/// Sign-out clears it with the tails; a chat the page forgets (purged, an attach that failed) is
/// forgotten here too; an incognito chat's page is never kept (``AgentPageProvider``).
/// The app has one, the chat tails' (``AgentPaneTailCache/snapshots``), whose lifecycle it shares.
@MainActor
public final class AgentPaneChatSnapshots {
    /// Most bytes one copy may take as UTF-8 JSON: four times the page's own 256 KiB bound
    /// (chatSnapshot/shared.ts), for the reason ``AgentPaneTailCache/bytes`` gives, plus the chat's render
    /// seed beside it (``seedGlobal``, at most seed.rs `MAX_SEED_BYTES`).
    public nonisolated static let bytes = 2 * 1024 * 1024
    /// The page's global for the chat's render seed, its rows as data (chatSnapshot/dataSeed.ts `SEED_GLOBAL`):
    /// the real page draws from it in its first frame, then reconciles live rows over it (Leo, 2026-12-09:
    /// "is there a way to carry that over + have it be mildly interactable even as stuff comes in?").
    nonisolated static let seedGlobal = "__cmuxRestoredSnapshot"
    /// Why none was served (dataSeed.ts `SEED_MISS_GLOBAL`): Rust's refusal or `none`.
    nonisolated static let seedMissGlobal = "__cmuxRestoredSnapshotWhy"
    /// The pane protocol this build's page draws rows of (paneSnapshot.ts takes `protocolVersion` 1 only).
    nonisolated static let seedProtocolVersion: UInt32 = 1
    private nonisolated static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.seed")

    /// The seed `kept` carries for chat `sessionId` when Rust's verdict on its header says it draws
    /// (cmux-layout-cache seed.rs `seed_use`), or the reason it does not.
    nonisolated static func seed(_ kept: JSONValue?, for sessionId: String) -> (seed: JSONValue?, why: String) {
        guard let seed = kept?["seed"], case .object = seed else { return (nil, "none") }
        guard let header = seed["header"], case .object = header else { return (nil, "format") }
        guard let verdict = LayoutCacheFFI.seedUse(headerJSON: header.compactText, sessionId: sessionId,
                                                   protocolVersion: seedProtocolVersion)
        else { return (nil, "format") }
        if verdict.draws { return (seed, "draw") }
        let why = verdict.why ?? "refused"
        logger.info("chat seed refused: \(why, privacy: .public)")
        return (nil, why)
    }
    /// The page's global the served script sets (chatSnapshot/shared.ts `SNAPSHOT_GLOBAL`).
    nonisolated static let global = "__cmuxChatSnapshot"
    /// The page's global for the theme key it gets now (chatSnapshot/shared.ts `SNAPSHOT_THEME_GLOBAL`).
    nonisolated static let themeGlobal = "__cmuxChatSnapshotTheme"
    /// The page's global for the pane theme values it gets now (chatSnapshot/shared.ts
    /// `SNAPSHOT_AGENT_THEME_GLOBAL`): a copy drawn under another theme takes their `--agent-*` colors.
    nonisolated static let agentThemeGlobal = "__cmuxChatSnapshotAgentTheme"
    /// The page's global for the prompt its composer showed when the copy (or the miss) was written
    /// (chatSnapshot/restoredDraft.ts `RESTORED_DRAFT`): the next document's composer holds it from
    /// its first frame, whether or not a copy draws (Leo, 2026-11-22: "composer dips down then goes
    /// back up").
    nonisolated static let draftGlobal = "__cmuxRestoredDraft"
    /// Most UTF-16 units of a prompt kept (chatSnapshot/restoredDraft.ts `SNAPSHOT_DRAFT_MAX_CHARS`);
    /// a longer one is not kept, never cut.
    nonisolated static let draftMaxUnits = 64 * 1024

    /// The prompt `fields` carries, when it is one this keeps and serves.
    nonisolated static func draft(_ fields: JSONValue?) -> String? {
        guard let draft = fields?["draft"]?.stringValue, !draft.isEmpty, draft.utf16.count <= draftMaxUnits else { return nil }
        return draft
    }
    /// The dynamic prefix the document loads it from.
    nonisolated static let prefix = "__snapshot"

    /// The disk; nil keeps nothing (a test host, the gallery). Unless set, the folder beside the
    /// tails', made on first use once the app made its state store.
    public var disk: AgentPaneTailDisk? {
        get {
            if let configuredDisk { return configuredDisk }
            guard let anchors = AgentPaneScrollAnchors.shared else { return nil }
            let disk = anchors.file.map { file in
                anchors.files.tails(in: file.deletingLastPathComponent().appending(path: "agent-chat-snapshots")) {
                    AgentPaneTailDisk(directory: $0, bytes: Self.bytes, qos: .userInitiated, accepts: { AgentPaneChatSnapshots.holds($0) })
                }
            }
            configuredDisk = .some(disk)
            return disk
        }
        set {
            configuredDisk = .some(newValue)
            memory.removeAll()
        }
    }
    private var configuredDisk: AgentPaneTailDisk??

    init() {}

    /// Whether `snapshot` is a page copy this keeps: an object with its markup, or the page's reason it
    /// wrote none (`miss`, served as why nothing drew). Its size is the disk's bound.
    nonisolated static func holds(_ snapshot: JSONValue) -> Bool {
        guard case .object(let fields) = snapshot else { return false }
        if case .string(let miss)? = fields["miss"], fields["html"] == nil { return !miss.isEmpty }
        guard case .string(let html)? = fields["html"], !html.isEmpty, case .number? = fields["v"] else { return false }
        return true
    }

    /// Whether `kept` is a copy the page draws (not only the reason it wrote none).
    nonisolated static func draws(_ kept: JSONValue) -> Bool {
        if case .object(let fields) = kept, case .string? = fields["html"] { true } else { false }
    }

    /// Bounded in-memory LRU of recent chat snapshots so `__snapshot/chat.js` answers synchronously
    /// via `readyResource` without flushing the coalescing disk writer or re-decoding JSON from disk.
    private static let memoryCapacity = 24
    private var memory: [(sessionId: String, snapshot: JSONValue)] = []

    /// Synchronous in-memory lookup of a chat's kept snapshot, or nil on a cold miss.
    public func cachedSnapshot(for sessionId: String) -> JSONValue? {
        guard disk != nil, AgentPaneTailCache.shared.acceptsTails else { return nil }
        return memory.last { $0.sessionId == sessionId }?.snapshot
    }

    private func holdInMemory(_ snapshot: JSONValue?, for sessionId: String) {
        memory.removeAll { $0.sessionId == sessionId }
        if let snapshot {
            memory.append((sessionId, snapshot))
            if memory.count > Self.memoryCapacity {
                memory.removeFirst(memory.count - Self.memoryCapacity)
            }
        }
    }

    /// Keeps `snapshot` for chat `sessionId`; nil, or one this does not hold, forgets the one kept.
    public func remember(_ snapshot: JSONValue?, for sessionId: String) {
        guard AgentPaneTailCache.shared.acceptsTails else { return }
        let held: JSONValue? = if let snapshot, Self.holds(snapshot), snapshot.compactText.utf8.count <= Self.bytes { snapshot } else { nil }
        if disk != nil { holdInMemory(held, for: sessionId) }
        else { holdInMemory(nil, for: sessionId) }
        disk?.write(held, for: sessionId)
    }

    /// The copy kept for `sessionId`, read off the main thread; nil when none is, or the lifecycle
    /// changed while it read (sign-out).
    public func snapshot(for sessionId: String) async -> JSONValue? {
        let cache = AgentPaneTailCache.shared
        guard let disk, cache.acceptsTails else { return nil }
        if let hit = cachedSnapshot(for: sessionId) { return hit }
        let generation = cache.generation
        let read = await disk.read(sessionId)
        guard generation == cache.generation, cache.acceptsTails else { return nil }
        if let hit = cachedSnapshot(for: sessionId) { return hit }
        if let read { holdInMemory(read, for: sessionId) }
        return read
    }

    /// Forgets every copy (sign-out, with the tails).
    func clear() {
        newest.removeAll()
        memory.removeAll()
        disk?.clear()
    }

    /// When the newest write per chat this launch was taken (`savedAt`, the page's `Date.now()`; a
    /// write with none is stamped when it arrives): a copy, a miss or a forget. Two pages can show
    /// one chat, and a forget (a purged chat) can arrive before a copy captured earlier, so a copy or
    /// miss taken before the newest write is never kept over it, whichever arrives last. A forget
    /// always applies. One number per chat written to this launch.
    private var newest: [String: Double] = [:]

    /// The ops the page sends: `chat.snapshot.put {sessionId, html, ...}` (no `html` forgets it) and
    /// `chat.snapshot.get {sessionId}`, which answers the kept copy or null.
    nonisolated static func handles(method: String) -> Bool {
        method == "chat.snapshot.put" || method == "chat.snapshot.get"
    }

    /// Answers one op. `allowed` is false for an incognito chat (nothing kept, nothing read), and a
    /// page from before a sign-out (`pageGeneration`) writes nothing.
    func reply(_ method: String, params: JSONValue, op: String, allowed: Bool, pageGeneration: UInt64) async throws -> JSONValue {
        guard case .object(var body) = params, case .string(let session)? = body["sessionId"], !session.isEmpty
        else { throw PageError.invalidParams(op) }
        if method == "chat.snapshot.get" {
            guard allowed, let kept = await snapshot(for: session), Self.draws(kept) else { return .null }
            return kept
        }
        // A put answers `{kept}`: whether this keeps it (the page's own record of its writes), and on a
        // refusal `{why}`, which the page records and the launch harness reports ("refused: incognito").
        guard allowed else { return Self.refused("incognito", session) }
        guard pageGeneration == AgentPaneTailCache.shared.generation, AgentPaneTailCache.shared.acceptsTails
        else { return Self.refused("signed-out", session) }
        body["sessionId"] = nil
        // A copy or miss taken before the newest write (another page of the chat wrote since, or the
        // chat was forgotten) is dropped; a forget always applies.
        let stamp: Double = if case .number(let savedAt)? = body["savedAt"] { savedAt } else { Date().timeIntervalSince1970 * 1000 }
        let forgets = body["html"] == nil && body["miss"] == nil
        if !forgets, let latest = newest[session], stamp < latest { return Self.refused("older", session) }
        newest[session] = max(newest[session] ?? stamp, stamp)
        // Typed: an untyped `nil` could read as `JSONValue.null` (ExpressibleByNilLiteral). With no
        // markup, the page's reason (`miss`) is kept in its place, for the next document's record.
        let kept: JSONValue? = if case .string? = body["html"] {
            .object(body)
        } else if case .string(let miss)? = body["miss"], !miss.isEmpty {
            // The composer's prompt stays with the reason: the next document holds it with no copy too.
            // The render seed too: it draws when the copy could not be written (dataSeed.ts).
            .object(["miss": .string(String(miss.prefix(200)))]
                .merging(Self.draft(.object(body)).map { ["draft": .string($0)] } ?? [:]) { a, _ in a }
                .merging(body["seed"].map { ["seed": $0] } ?? [:]) { a, _ in a })
        } else {
            .none
        }
        remember(kept, for: session)
        guard let kept else { return ["kept": .bool(false)] }
        guard disk != nil else { return Self.refused("no-store", session) }
        guard Self.draws(kept) else { return Self.refused("not-drawn", session) }
        return ["kept": .bool(true)]
    }

    /// A put this store does not keep, and why: `incognito` (the pane may not keep copies: an incognito
    /// window's, or one the app never told whether it is), `signed-out`, `older` (a newer write won),
    /// `no-store` (no disk) or `not-drawn` (a miss with nothing that draws). Logged at info level (puts are rare: a hide or rest).
    private static func refused(_ why: String, _ session: String) -> JSONValue {
        logger.info("chat.snapshot.put refused: \(why, privacy: .public) chat=\(session.prefix(12), privacy: .public)")
        return ["kept": .bool(false), "why": .string(why)]
    }

    /// The script the document loads (async) beside its bundle: sets the page's global to chat
    /// `sessionId`'s copy, or to null when there is none (or no chat, or it may not be kept), then
    /// calls the page's boot, which draws it (chatSnapshot/boot.ts). `read` is that chat's copy
    /// already being read (``AgentPageResources``), so the answer waits on no second read.
    func script(for sessionId: String?, allowed: Bool, themeKey: String? = nil, agentTheme: JSONValue? = nil,
                read: Task<JSONValue?, Never>? = nil) async -> Data {
        var kept: JSONValue?
        if allowed, let sessionId, !sessionId.isEmpty {
            let cache = AgentPaneTailCache.shared
            let generation = cache.generation
            if let read { kept = await read.value } else { kept = await snapshot(for: sessionId) }
            // A sign-out while it read: what was read is no one's to serve.
            if generation != cache.generation || !cache.acceptsTails { kept = nil }
        }
        return script(for: sessionId, allowed: allowed, themeKey: themeKey, agentTheme: agentTheme, kept: kept)
    }

    /// ``script(for:allowed:themeKey:read:)`` once the chat's copy is read: `kept` is what the store
    /// holds for it, nil for none.
    func script(for sessionId: String?, allowed: Bool, themeKey: String?, agentTheme: JSONValue? = nil,
                kept: JSONValue?) -> Data {
        var text = "self.\(Self.global)="
        // Why there is none, for the page's own record (chatSnapshot/live.ts `chatSnapshotReport`).
        var why = "kept"
        if !allowed {
            why = "not-kept-here"
        } else if sessionId?.isEmpty ?? true {
            why = "no-chat"
        }
        if why == "kept", let kept, Self.draws(kept) {
            kept.appendCompactText(to: &text)
        } else {
            if why == "kept" { why = disk == nil ? "no-store" : kept?["miss"]?.stringValue.map { "none: \($0)" } ?? "none" }
            text += "null"
        }
        text += ";self.\(Self.global)Why="
        JSONValue.string(why).appendCompactText(to: &text)
        // The theme the page gets now: a copy drawn under another one is not drawn.
        text += ";self.\(Self.themeGlobal)="
        JSONValue.string(themeKey ?? "").appendCompactText(to: &text)
        // Its colors too: the pane's own theme reaches the page only with the handshake, so a copy
        // drawn under another theme of the same appearance would draw the old one's until the swap.
        text += ";self.\(Self.agentThemeGlobal)="
        (agentTheme ?? .null).appendCompactText(to: &text)
        // The page's boot (chatSnapshot/shared.ts `SNAPSHOT_BOOT_GLOBAL`), absent until it ran: it
        // then reads the globals itself.
        // The restored tab's identity is available before its daemon handshake. This is only
        // presentation context for its retained tail; it grants no transport or send authority.
        text += ";self.__cmuxRestoredChat="
        if allowed, let sessionId, !sessionId.isEmpty { JSONValue.string(sessionId).appendCompactText(to: &text) }
        else { text += "null" }
        // The prompt the chat's composer showed, set only when there is one (with or without a copy).
        if allowed, sessionId?.isEmpty == false, let draft = Self.draft(kept) {
            text += ";self.\(Self.draftGlobal)="
            JSONValue.string(draft).appendCompactText(to: &text)
        }
        // The chat's render seed, when Rust's verdict on it says it draws; else why not (dataSeed.ts). Nothing
        // at all when none was kept: the page then opens from its copy or its tail, as before seeds.
        if allowed, let sessionId, !sessionId.isEmpty, kept?["seed"] != nil {
            let (seed, why) = Self.seed(kept, for: sessionId)
            if let seed {
                text += ";self.\(Self.seedGlobal)="
                seed.appendCompactText(to: &text)
            } else {
                text += ";self.\(Self.seedGlobal)=null;self.\(Self.seedMissGlobal)="
                JSONValue.string(why).appendCompactText(to: &text)
            }
        }
        // A launch harness reads the launch marks: the page's settle watch (launchSettle.ts) runs only then.
        if LaunchMarkSink.shared.isActive { text += ";self.__cmuxLaunchMeasured=true" }
        text += ";self.dispatchEvent(new Event('cmux-restored-chat'));self.\(Self.global)Boot?.();"
        return Data(text.utf8)
    }
}
