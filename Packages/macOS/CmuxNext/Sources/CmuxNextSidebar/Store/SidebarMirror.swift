public import Foundation
import CCmuxLayoutReducerFFI
import os

/// The client's copy of the sidebar document, run by the same Rust reducer
/// the daemon runs (cmux-layout-reducer-ffi `cmux_sidebar_mirror_*`): the
/// confirmed document plus the pending intents. Swift calls it only on
/// load, an echoed batch, an intent, a structural view rebuild and a drag's
/// begin; never per mouse-move and never per status tick (CONTRACT.md).
/// Its owner calls it on the main actor; `projection` alone may run off it (a structural rebuild is the slow call), so
/// every FFI call holds `gate`.
@MainActor
public final class SidebarMirror {
    /// FFI calls this process made, by entry (`load`, `batch`, `intent`,
    /// `view`, `drag_begin`, `project`, and `project_main` for those made on the main thread), for `debug.sidebar_rows`: a drag adds one
    /// `drag_begin` and one `intent`, nothing per mouse-move.
    public private(set) static var calls: [String: Int] = [:]
    /// Held for each FFI call: the Rust mirror (`cmux-layout-reducer-ffi`) takes `&mut Mirror` per call,
    /// `cmux_sidebar_mirror_project` mutates `self.rows` (read by `cmux_sidebar_mirror_drag_begin`), and no
    /// clone/snapshot FFI exists yet (`Mirror::new()` also generates a random local-id prefix). `projection`
    /// runs off the main actor; JSON encode/decode and model conversion all stay outside this lock.
    private nonisolated let gate = OSAllocatedUnfairLock()

    /// Why an intent was not applied (`cross_machine`, `provider_owned`, ...).
    public nonisolated struct Refusal: Error, Hashable, Sendable {
        public var code: String

        /// `code`: the reducer's refusal, from the mirror or from the daemon's `validation.invalid` reason.
        public init(code: String) { self.code = code }
    }

    /// The mirror handle. Used under `gate` only; the deinit frees it once nothing else can.
    // crash-allow: the handle is never shared; only the owning mirror (under `gate`) and its deinit touch it.
    private nonisolated struct Handle: @unchecked Sendable { let pointer: OpaquePointer? }
    private let owned: Handle
    /// Never null (`cmux_sidebar_mirror_new` is `Box::into_raw`); every `cmux_sidebar_mirror_*` call answers null for
    /// a null handle anyway, which each call here reads as no reply.
    private nonisolated var handle: OpaquePointer? { owned.pointer }

    /// A new, empty mirror.
    public init() {
        owned = Handle(pointer: cmux_sidebar_mirror_new())
    }

    nonisolated deinit {
        cmux_sidebar_mirror_free(owned.pointer)
    }

    /// One typed call: JSON in, a reply the mirror owns (valid until the next typed call), read at once.
    private func call<Typed, Value>(_ name: String, _ entry: (OpaquePointer?, UnsafePointer<UInt8>?, Int) -> UnsafePointer<Typed>?,
                                    _ request: Data, _ read: (Typed) -> Value?) -> Value? {
        count(name)
        // The typed reply lives in the mirror until its next call: read it before the gate opens.
        return gate.withLockUnchecked {
            request.withUnsafeBytes { input in
                entry(handle, input.bindMemory(to: UInt8.self).baseAddress, request.count).flatMap { read($0.pointee) }
            }
        }
    }

    /// Counts one FFI call in ``calls``. `projection` runs off the main actor, so its main-actor caller counts it.
    func count(_ name: String) { Self.calls[name, default: 0] += 1 }

    /// The JSON load (`{ok, revision, dropped:[key]}`): the typed reply has no `dropped`. A load is rare.
    private func load(raw: Data) -> [String]? {
        guard let reply = json("load", cmux_sidebar_mirror_load, raw), reply.ok == true else { return nil }
        return reply.dropped ?? []
    }

    /// The JSON batch (its reply's `dropped`), for a caller that follows some pending intents.
    private func applyBatchDropping(raw: Data) -> JSONReply? { json("batch", cmux_sidebar_mirror_apply_batch, raw) }

    /// One JSON call: JSON in, a reply string the caller frees, decoded at once.
    private func json(_ name: String, _ entry: (OpaquePointer?, UnsafePointer<UInt8>?, Int) -> UnsafeMutablePointer<CChar>?,
                      _ request: Data) -> JSONReply? {
        count(name)
        return json(name, entry, request, as: JSONReply.self)
    }

    private nonisolated func json<Value: Decodable>(_ name: String, _ entry: (OpaquePointer?, UnsafePointer<UInt8>?, Int) -> UnsafeMutablePointer<CChar>?,
                                        _ request: Data, as type: Value.Type) -> Value? {
        reply(name, entry, request).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    /// One JSON call's reply bytes.
    private nonisolated func reply(_ name: String, _ entry: (OpaquePointer?, UnsafePointer<UInt8>?, Int) -> UnsafeMutablePointer<CChar>?,
                                   _ request: Data) -> Data? {
        let handle = handle
        // The reply string is the caller's own (freed here), so only the call holds the gate.
        guard let text = gate.withLockUnchecked({
            request.withUnsafeBytes { entry(handle, $0.bindMemory(to: UInt8.self).baseAddress, request.count) }
        }) else { return nil }
        defer { cmux_sidebar_mirror_string_free(text) }
        return Data(bytes: text, count: strlen(text))
    }
    private func applyBatch(raw: Data) -> Reply? { call("batch", cmux_sidebar_mirror_apply_batch_typed, raw, Reply.init) }
    private func applyIntent(raw: Data) -> Reply? { call("intent", cmux_sidebar_mirror_apply_intent_typed, raw, Reply.init) }
    private func view(raw: Data) -> [SidebarDocRow]? { call("view", cmux_sidebar_mirror_view_typed, raw, Self.rows) }
    private func dragBegin(raw: Data) -> [String: SidebarDocAcceptance]? {
        call("drag_begin", cmux_sidebar_mirror_drag_begin_typed, raw, Self.acceptance)
    }

    /// The reply's strings (`CmuxSidebarStrings`): string i is bytes[offsets[i] ..< offsets[i + 1]].
    private static func strings(_ table: CmuxSidebarStrings) -> [String] {
        guard table.count > 0, let bytes = table.bytes, let offsets = table.offsets else { return [] }
        return (0..<Int(table.count)).map { index in
            let start = Int(offsets[index])
            return String(decoding: UnsafeBufferPointer(start: bytes + start, count: Int(offsets[index + 1]) - start), as: UTF8.self)
        }
    }

    /// `CMUX_SIDEBAR_NONE` (and an out-of-range index) is nil.
    private static func string(_ strings: [String], _ index: UInt32) -> String? {
        index == UInt32.max || Int(index) >= strings.count ? nil : strings[Int(index)]
    }

    private static func rows(_ reply: CmuxSidebarRows) -> [SidebarDocRow]? {
        guard reply.ok != 0 else { return nil }
        let strings = strings(reply.strings)
        let text = { (index: UInt32) in string(strings, index) }
        return UnsafeBufferPointer(start: reply.rows, count: Int(reply.row_count)).compactMap { row in
            guard let key = text(row.key), let section = text(row.section) else { return nil }
            var ref: SidebarDocWorkspaceRef?
            if let session = text(row.ref_session), let workspace = text(row.ref_workspace) {
                ref = SidebarDocWorkspaceRef(sessionID: session, workspaceID: workspace)
            }
            return SidebarDocRow(key: key, kind: text(row.kind) ?? "item", section: section, parent: text(row.parent), depth: Int(row.depth),
                                 // CMUX_SIDEBAR_ROW_DIMMED 1, CMUX_SIDEBAR_ROW_ARCHIVED 4.
                                 item: text(row.item), dimmed: row.flags & 1 != 0, archived: row.flags & 4 != 0, ref: ref)
        }
    }

    private static func acceptance(_ reply: CmuxSidebarAcceptanceTable) -> [String: SidebarDocAcceptance]? {
        guard reply.ok != 0 else { return nil }
        let strings = strings(reply.strings)
        var table: [String: SidebarDocAcceptance] = [:]
        table.reserveCapacity(Int(reply.count))
        for entry in UnsafeBufferPointer(start: reply.entries, count: Int(reply.count)) {
            guard let key = string(strings, entry.key) else { continue }
            // CMUX_SIDEBAR_ACCEPT_BEFORE 1, _INTO 2, _AFTER 4.
            table[key] = SidebarDocAcceptance(before: entry.flags & 1 != 0, into: entry.flags & 2 != 0, after: entry.flags & 4 != 0,
                                              refusal: string(strings, entry.refusal))
        }
        return table
    }

    // MARK: Calls

    /// Replaces the confirmed document with a `sidebar.get` reply; pending
    /// intents the new document refuses are dropped. Their keys; nil when the
    /// document was not loaded.
    @discardableResult
    public func load(_ document: Data) -> [String]? { load(raw: document) }

    /// What a batch did to the mirror.
    public enum BatchOutcome: Hashable, Sendable {
        /// Applied: the confirmed revision now (an intent with the batch's key is no longer pending).
        case applied(revision: UInt64?)
        /// Older than the confirmed document: nothing changed.
        case stale
        /// A revision was skipped, or the batch could not be read: fetch the document again.
        case refetch
    }

    /// Applies one echoed batch (`{revision, previous_revision?, idempotency_key?, changes}`).
    public func apply(batch: Data) -> BatchOutcome {
        guard let reply = applyBatch(raw: batch), reply.ok else { return .refetch }
        return reply.stale ? .stale : .applied(revision: reply.revision)
    }

    /// `apply(batch:)`, with the keys of the pending intents it settled or dropped (they no longer apply). The JSON
    /// call: only while a caller follows a pending intent of its own (a Chief change).
    public func applyDropping(batch: Data) -> (outcome: BatchOutcome, dropped: [String]) {
        guard let reply = applyBatchDropping(raw: batch) else { return (.refetch, []) }
        let dropped = reply.dropped ?? []
        guard reply.ok == true, reply.refetch != true else { return (.refetch, dropped) }
        return (reply.stale == true ? .stale : .applied(revision: reply.revision.flatMap { UInt64($0) }), dropped)
    }

    /// Drops the pending intent `key` (the daemon refused it; no batch will echo it). Returns the keys of the later
    /// pending intents its replay dropped with it (a Chief add over the Chief the refusal put back).
    @discardableResult
    public func reject(_ key: String) -> [String] {
        guard let body = try? JSONEncoder().encode(Rejected(idempotencyKey: key)) else { return [] }
        return applyBatchDropping(raw: body)?.dropped ?? []
    }

    /// Applies an intent optimistically (the daemon's reply or batch
    /// settles it) and returns its ops as the mirror stamped them (the ids it
    /// minted for added items: send these, so the echo and the inverse name
    /// the same items). Throws the reducer's refusal.
    @discardableResult
    public func apply(intent: SidebarMirrorIntent) throws -> Data? {
        guard let request = intent.encodedRequest(), let reply = applyIntent(raw: request) else {
            throw Refusal(code: "unavailable")
        }
        guard reply.ok else { throw Refusal(code: reply.refusal ?? "unavailable") }
        return reply.ops
    }

    /// The flat rows the sidebar draws, in order (typed FFI rows: no JSON decode).
    public func rows(_ request: SidebarViewRequest) -> [SidebarDocRow]? {
        SidebarPerfCounters.timedMirror {
            guard let body = try? JSONEncoder().encode(request) else { return nil }
            return view(raw: body)
        }
    }

    /// The sections the rows of `request` draw, regrouped by the reducer (`sidebar_doc::project`) from the document as
    /// shown, pending intents included. One JSON call, only on a structural rebuild; its rows are the next drag's.
    /// Callable off the main actor (`SidebarDocStore.show(live:connectedRemotes:)` makes it there).
    nonisolated func projection(_ request: SidebarViewRequest) -> SidebarDocWire.Projection? {
        SidebarPerfCounters.timedMirror {
            guard let body = try? JSONEncoder().encode(request) else { return nil }
            return json("project", cmux_sidebar_mirror_project, body, as: SidebarDocWire.Projection.self)
        }
    }

    /// The ops the reducer plans for `request` (`sidebar_doc::plan`: `{plan: "subgroup" | "host_group", ...}`) on the
    /// document as shown: the ops, or the refusal's code.
    func plan(_ request: [String: Any]) -> Result<[[String: Any]], Refusal> {
        count("plan")
        guard let body = try? JSONSerialization.data(withJSONObject: request), let answer = reply("plan", cmux_sidebar_mirror_plan, body),
              let object = try? JSONSerialization.jsonObject(with: answer) as? [String: Any] else {
            return .failure(Refusal(code: "unavailable"))
        }
        if let ops = object["ops"] as? [[String: Any]] { return .success(ops) }
        return .failure(Refusal(code: object["refusal"] as? String ?? "unavailable"))
    }

    /// What a drop of `items` may do next to each row, by row key (one call per drag).
    public func acceptance(dragging items: [String]) -> [String: SidebarDocAcceptance] {
        SidebarPerfCounters.timedMirror {
            guard let body = try? JSONEncoder().encode(["items": items]) else { return [:] }
            return dragBegin(raw: body) ?? [:]
        }
    }

    /// A reply's common fields (`CmuxSidebarReply`): `ok` (and not `refetch`), `stale`, `refusal` (or "error"), `revision`.
    private struct Reply {
        var ok = false, stale = false
        var refusal: String?
        var revision: UInt64?
        /// `apply_intent`'s stamped ops (a JSON array), sent on as bytes.
        var ops: Data?

        init(_ reply: CmuxSidebarReply) {
            ok = reply.ok != 0 && reply.refetch == 0
            stale = reply.stale != 0
            if reply.refusal_len > 0, let bytes = reply.refusal {
                refusal = String(decoding: UnsafeBufferPointer(start: bytes, count: reply.refusal_len), as: UTF8.self)
            }
            revision = reply.has_revision != 0 ? reply.revision : nil
            if reply.ops_len > 0, let bytes = reply.ops { ops = Data(bytes: bytes, count: reply.ops_len) }
        }
    }

    /// A JSON reply's fields the typed one lacks a use for: `dropped`, the keys of the pending intents that went.
    private struct JSONReply: Decodable {
        var ok: Bool?, stale: Bool?, refetch: Bool?
        var revision: String?
        var dropped: [String]?
    }

    private struct Rejected: Encodable {
        var idempotencyKey: String
        var rejected = true
        enum CodingKeys: String, CodingKey { case rejected; case idempotencyKey = "idempotency_key" }
    }

}

/// An optimistic intent for the mirror, `{idempotency_key, ops:[op]}`: a
/// move, a pin or unpin (the reducer's `move`, `pin`, `unpin` ops), or the
/// inverse ops the daemon returned (undo, redo).
public nonisolated struct SidebarMirrorIntent: Hashable, Sendable, Encodable {
    /// The ops as JSON (an array).
    public var ops: Data {
        didSet { structuredOp = nil }
    }
    public var idempotencyKey: String
    /// Kept for typed factories (`move`, `pin`, `unpin`) until `ops` is mutated so `encode(to:)` avoids
    /// decoding `ops` back into `AnyJSONValue`.
    private var structuredOp: Op?

    init(ops: Data, idempotencyKey: String) {
        self.ops = ops
        self.idempotencyKey = idempotencyKey
        self.structuredOp = nil
    }

    private init(ops: Data, idempotencyKey: String, structuredOp: Op?) {
        self.ops = ops
        self.idempotencyKey = idempotencyKey
        self.structuredOp = structuredOp
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ops == rhs.ops && lhs.idempotencyKey == rhs.idempotencyKey
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(ops)
        hasher.combine(idempotencyKey)
    }

    public static func move(_ items: [String], to target: SidebarDocTarget, key: String) -> SidebarMirrorIntent {
        op(Op(op: "move", items: items, to: target), key: key)
    }

    public static func pin(_ items: [String], key: String) -> SidebarMirrorIntent { op(Op(op: "pin", items: items), key: key) }
    public static func unpin(_ items: [String], key: String) -> SidebarMirrorIntent { op(Op(op: "unpin", items: items), key: key) }

    public static func apply(_ ops: Data, key: String) -> SidebarMirrorIntent { SidebarMirrorIntent(ops: ops, idempotencyKey: key) }

    private static func op(_ op: Op, key: String) -> SidebarMirrorIntent {
        SidebarMirrorIntent(ops: (try? JSONEncoder().encode([op])) ?? Data("[]".utf8), idempotencyKey: key, structuredOp: op)
    }

    private struct Op: Encodable, Sendable {
        var op: String
        var items: [String]
        var to: SidebarDocTarget?
    }

    enum CodingKeys: String, CodingKey {
        case ops
        case idempotencyKey = "idempotency_key"
    }

    /// Builds `{"idempotency_key":...,"ops":...}` by splicing the pre-encoded `ops` JSON array bytes directly,
    /// avoiding a `JSONDecoder` -> `AnyJSONValue` -> `JSONEncoder` round-trip on the main actor.
    func encodedRequest() -> Data? {
        guard structuredOp != nil else { return try? JSONEncoder().encode(self) }
        let isWhitespace = { (byte: UInt8) in byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }
        guard let start = ops.firstIndex(where: { !isWhitespace($0) }),
              let end = ops.lastIndex(where: { !isWhitespace($0) }),
              ops[start] == UInt8(ascii: "["), ops[end] == UInt8(ascii: "]") else { return nil }
        let slice = ops[start...end]
        var data = Data()
        data.reserveCapacity(27 + idempotencyKey.utf8.count + slice.count)
        data.append(contentsOf: #"{"idempotency_key":"#.utf8)
        Self.appendJSONString(idempotencyKey, to: &data)
        data.append(contentsOf: #","ops":"#.utf8)
        data.append(slice)
        data.append(UInt8(ascii: "}"))
        return data
    }

    private static func appendJSONString(_ value: String, to data: inout Data) {
        data.append(UInt8(ascii: "\""))
        for byte in value.utf8 {
            switch byte {
            case UInt8(ascii: "\""): data.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "\"")])
            case UInt8(ascii: "\\"): data.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "\\")])
            case 0x08: data.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "b")])
            case 0x09: data.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "t")])
            case 0x0A: data.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "n")])
            case 0x0C: data.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "f")])
            case 0x0D: data.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "r")])
            case 0x00..<0x20:
                data.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "u"), UInt8(ascii: "0"), UInt8(ascii: "0"),
                                         hexDigit(byte >> 4), hexDigit(byte & 0x0F)])
            default:
                data.append(byte)
            }
        }
        data.append(UInt8(ascii: "\""))
    }

    private static func hexDigit(_ nibble: UInt8) -> UInt8 {
        nibble < 10 ? UInt8(ascii: "0") + nibble : UInt8(ascii: "a") + (nibble - 10)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let structuredOp {
            try c.encode([structuredOp], forKey: .ops)
        } else {
            try c.encode(try JSONDecoder().decode(SidebarDocWire.AnyJSONValue.self, from: ops), forKey: .ops)
        }
        try c.encode(idempotencyKey, forKey: .idempotencyKey)
    }
}

/// `view`'s input: the live workspaces (the doc keeps closed ones only
/// where its section keeps them), the filter text and the collapsed groups
/// (empty: every group lists its members; the list folds them itself). The
/// window's own membership stays the App's (`SidebarSection.filter`).
public nonisolated struct SidebarViewRequest: Hashable, Sendable, Encodable {
    public var live: [SidebarDocWorkspaceRef]
    public var filter: String?
    public var collapsed: [String]

    public init(live: [SidebarDocWorkspaceRef], filter: String? = nil, collapsed: [String] = []) {
        self.live = live
        self.filter = filter
        self.collapsed = collapsed
    }
}
