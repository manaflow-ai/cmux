#if canImport(CCmuxHealthFFI)
import CCmuxHealthFFI
#endif
import CmuxNextCompat
import CmuxNextPageContract
import CmuxNextWakeups
import Foundation
import os

nonisolated extension AppHealth {
    // MARK: The model

    /// Now on the model's clock (ms since this object was made).
    func nowMs() -> UInt64 {
        let (seconds, attoseconds) = elapsed().components
        return UInt64(clamping: seconds) &* 1000 &+ UInt64(clamping: attoseconds / 1_000_000_000_000_000)
    }

    static func elapsedSince<C: Clock<Duration>>(now clock: C) -> @Sendable () -> Duration {
        let start = clock.now
        return { start.duration(to: clock.now) }
    }

    /// Runs one op under the lock, re-arms the one timer to its `nextTickMs`, and publishes the
    /// snapshot when it changed (outside the lock). `timed` ops get `nowMs`.
    @discardableResult
    func run(_ op: String, _ fields: [String: JSONValue], timed: Bool = true) -> JSONValue? {
        let now = nowMs()
        var request = fields
        if timed { request["nowMs"] = .number(Double(now)) }
        let body = Data(JSONValue.object(request).compactText.utf8)
        let (reply, publish) = box.withLock { box -> (JSONValue?, (UInt64, JSONValue, [@Sendable (JSONValue) -> Void])?) in
            guard let data = box.model.call(op, body), let reply = try? JSONValue.parse(data) else { return (nil, nil) }
            if reply["actions"]?.arrayValue?.contains(where: { $0["action"]?.stringValue == Repair.holdReplace.rawValue }) == true {
                box.holdReplaceAt = now
            }
            if reply["nextTickMs"] != nil {
                arm(&box, next: reply["nextTickMs"]?.doubleValue.flatMap { $0 > 0 ? UInt64(exactly: $0.rounded(.up)) : 0 },
                    part: reply["nextTickId"]?.stringValue, now: now)
            }
            // Compared by value: the first op's quiet snapshot equals the initial one and publishes nothing.
            guard let data = box.model.call("snapshot", Data()), let snapshot = try? JSONValue.parse(data),
                  snapshot != box.snapshot else { return (reply, nil) }
            box.snapshot = snapshot
            box.version += 1
            return (reply, (box.version, snapshot, Array(box.subscribers.values)))
        }
        if reply == nil, box.withLock({ $0.model.isLinked }) {
            logger.fault("health op \(op, privacy: .public) was refused")
        }
        if let (version, snapshot, subscribers) = publish {
            delivered.withLock { last in
                guard version > last else { return }
                last = version
                for subscriber in subscribers { subscriber(snapshot) }
            }
        }
        return reply
    }

    /// The one timer: armed to `next` (model ms), replaced only when the deadline moved; cancelled
    /// when the model has none.
    /// `part`: the part the deadline is for (the model's `nextTickId`), which the wakeup ledger names.
    private func arm(_ box: inout Box, next: UInt64?, part: String? = nil, now: UInt64) {
        guard box.armedAt != next || (next != nil && !timer.isScheduled) else { return }
        box.armedAt = next
        guard let next else {
            timer.cancel()
            return
        }
        let delay = Duration.milliseconds(Int64(clamping: next > now ? next - now : 0))
        // wakeup-allow: one one-shot deadline at the model's next expiry; cancelled when it has none.
        timer.schedule(after: delay, reason: part.map { "deadline " + Self.ledgerName($0) } ?? "deadline") { [weak self] in
            self?.tick()
        }
    }

    /// A part id for the ledger: its kind and a short name (`page:4F2A…` keeps 8 characters after the kind).
    static func ledgerName(_ id: String) -> String {
        let parts = id.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let kind = parts.first, let name = parts.last else { return String(id.prefix(24)) }
        return kind + ":" + name.prefix(8)
    }

    private func tick() {
        box.withLock { $0.armedAt = nil }
        dispatch(actions(of: run("tick", [:])))
    }

    func actions(of reply: JSONValue?) -> [Action] {
        (reply?["actions"]?.arrayValue ?? []).compactMap { value in
            guard let id = value["id"]?.stringValue, let kind = Kind(rawValue: value["kind"]?.stringValue ?? ""),
                  let action = Repair(rawValue: value["action"]?.stringValue ?? "") else { return nil }
            let token = value["token"]?.doubleValue.flatMap { UInt64(exactly: $0) }
            return Action(id: id, kind: kind, action: action, attempt: value["attempt"]?.intValue ?? 1, token: token,
                          label: value["label"]?.stringValue, cause: value["cause"]?.stringValue)
        }
    }

    /// Each action to its kind's repair, one task each; `holdReplace` is a flag (``holdsReplace``), not a repair.
    func dispatch(_ actions: [Action]) {
        for action in actions where action.action != .holdReplace && action.action != .none {
            guard let handler = box.withLock({ $0.repairs[action.kind] }) else {
                logger.error("health: no repair for \(action.kind.rawValue, privacy: .public) \(action.action.rawValue, privacy: .public)")
                report(action, ok: false)
                continue
            }
            // Which part (its id and label) and why: "health: reloadPage for page page:12 (Agent chat), attempt 1:
            // Not answering for 10 s." A bare "for page" names no chat and no cause.
            logger.notice("health: \(action.action.rawValue, privacy: .public) for \(action.kind.rawValue, privacy: .public) \(action.id, privacy: .public) (\(action.label ?? "?", privacy: .public)), attempt \(action.attempt): \(action.cause ?? "no cause given", privacy: .public)")
            // task-owner: one repair per model action; ends when the owner's handler returns (each is bounded).
            Task(priority: .utility) { [weak self] in
                let ok = await handler(action)
                self?.report(action, ok: ok)
            }
        }
    }

    private func report(_ action: Action, ok: Bool) {
        var fields: [String: JSONValue] = ["id": .string(action.id), "action": .string(action.action.rawValue), "ok": .bool(ok)]
        if let token = action.token { fields["token"] = .number(Double(token)) }
        run("repairResult", fields)
    }
}

/// The Rust model's handle (one per ``AppHealth``, only touched under its lock).
nonisolated final class AppHealthModel {
    #if canImport(CCmuxHealthFFI)
    private let handle: OpaquePointer?

    init() {
        handle = cmux_health_new()
    }

    deinit {
        if let handle { cmux_health_free(handle) }
    }

    var isLinked: Bool { handle != nil }

    /// ABI 2 added the page's rest beat (cmux-health-core `Health::rest`).
    var takesRestBeats: Bool { handle == nil || cmux_health_abi_version() >= 2 }

    /// One op's reply (JSON), nil when the model refused it.
    func call(_ op: String, _ request: Data) -> Data? {
        guard let handle else { return nil }
        var out = CmuxHealthBytes(ptr: nil, len: 0)
        let code: Int32 = request.withUnsafeBytes { raw in
            op.withCString { name in
                cmux_health_call(handle, name, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
            }
        }
        defer { cmux_health_bytes_free(out) }
        guard code == CMUX_HEALTH_OK else { return nil }
        guard let bytes = out.ptr, out.len > 0 else { return Data() }
        return Data(bytes: bytes, count: out.len)
    }
    #else
    var isLinked: Bool { false }
    var takesRestBeats: Bool { true }

    func call(_ op: String, _ request: Data) -> Data? { nil }
    #endif
}
