#if canImport(CCmuxBrowserProfileFFI)
internal import CCmuxBrowserProfileFFI
#endif
import Foundation
import CmuxNextCompat

/// The handle of one profile root's owner in Rust (`cmux-browser-profile`, `include/cmux_browser_profile.h`, module
/// `CCmuxBrowserProfileFFI` of the app FFI). Every call goes to Rust under one lock (Rust wants the handle used by one
/// thread at a time); each reply is Rust's JSON object. A build whose app FFI has no such module makes no owner
/// (``init(identity:)`` is nil) and the launch stays unmanaged.
nonisolated final class CEFProfileOwner: Sendable {
    /// Whether this build carries the owner.
    static var isAvailable: Bool {
        #if canImport(CCmuxBrowserProfileFFI)
        true
        #else
        false
        #endif
    }

    /// The FFI's JSON shapes and functions this file reads (`CMUX_BROWSER_PROFILE_ABI_VERSION`); another library makes no owner.
    static let abiVersion: UInt32 = 1

    /// The plain state names, in `CmuxBrowserProfileState`'s order.
    static let stateNames = ["created", "closed", "locked", "migrating", "open", "closing", "corrupt_recovering",
                             "held_elsewhere", "downgrade_copy", "refused"]

    /// The handle's address: Rust dereferences it only under the lock, one call at a time, as the FFI requires.
    private struct Handle: Sendable {
        let address: UInt
        var pointer: OpaquePointer { OpaquePointer(bitPattern: address)! }  // never 0: made from a non-null pointer
    }
    private let handle: Mutex<Handle?>

    typealias Reply = CEFProfileLifecycle.Reply
    typealias Out = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>

    #if canImport(CCmuxBrowserProfileFFI)
    init?(identity: CEFProfileLifecycle.Identity) {
        let config: [String: String] = ["root": identity.root.path(percentEncoded: false), "bundle_id": identity.bundleID,
                                        "app_version": identity.appVersion]
        guard let data = try? JSONSerialization.data(withJSONObject: config),
              cmux_browser_profile_abi_version() == Self.abiVersion,
              let pointer = data.withUnsafeBytes({ cmux_browser_profile_new($0.bindMemory(to: UInt8.self).baseAddress, $0.count) })
        else { return nil }
        handle = Mutex(Handle(address: UInt(bitPattern: pointer)))
    }

    deinit {
        handle.withLock { held in
            if let held { cmux_browser_profile_free(held.pointer) }
            held = nil
        }
    }

    func acquire() -> Reply { call { cmux_browser_profile_acquire($0, $1) } }
    func waitForRelease(milliseconds: Int) -> Reply {
        call { cmux_browser_profile_wait_for_release($0, UInt64(max(0, milliseconds)), $1) }
    }
    func plan(_ engine: CEFProfileLifecycle.Engine) -> Reply {
        call((try? JSONEncoder().encode(engine)) ?? Data("{}".utf8)) { cmux_browser_profile_plan($0, $1, $2, $3) }
    }
    func beginMigration() -> Reply { call { cmux_browser_profile_begin_migration($0, $1) } }
    func commit() -> Reply { call { cmux_browser_profile_commit($0, $1) } }
    func rollback() -> Reply { call { cmux_browser_profile_rollback($0, $1) } }
    func recover() -> Reply { call { cmux_browser_profile_recover($0, $1) } }
    func open() -> Reply { call { cmux_browser_profile_open($0, $1) } }

    /// After Chromium's last flush: the clean-close stamp (with `counts`, or counted from the files) and the lock released.
    @discardableResult
    func close(counts: [String: Int]?) -> Reply {
        call(Self.json(counts)) { cmux_browser_profile_close($0, $1, $2, $3) }
    }

    /// The plain state name.
    var state: String {
        handle.withLock { held in held.map { Self.name(cmux_browser_profile_state($0.pointer)) } ?? "closed" }
    }

    /// The detector's drop against the last clean close for `counts` (`Profile-<uuid>`: persistent rows; nil: counted
    /// from the files), or nil.
    func checkAfterOpen(counts: [String: Int]?) -> [String: Any]? {
        var dropped = false
        let reply = call(Self.json(counts)) { pointer, bytes, count, out in
            dropped = cmux_browser_profile_check_after_open(pointer, bytes, count, out)
            return cmux_browser_profile_state(pointer)
        }
        if let error = reply.error { CEFProfileLifecycle.logger.error("cookie check: \(error, privacy: .public)") }
        return dropped ? reply.object : nil
    }

    /// The person cleared `profileFolder`'s cookies for all time.
    @discardableResult
    func recordClear(profileFolder: String) -> Bool {
        handle.withLock { held in
            guard let held else { return false }
            var name = profileFolder
            return name.withUTF8 { cmux_browser_profile_record_clear(held.pointer, $0.baseAddress, $0.count) }
        }
    }

    /// Whether to flush at `event`, `since` after the last flush (nil: never flushed).
    static func flushDue(_ event: CEFProfileLifecycle.FlushEvent, since: Duration?) -> Bool {
        cmux_browser_profile_flush_due(CmuxBrowserProfileFlushEvent(rawValue: event.rawValue), seconds(since))
    }

    private static func name(_ state: CmuxBrowserProfileState) -> String {
        let index = Int(state.rawValue)
        return stateNames.indices.contains(index) ? stateNames[index] : "closed"
    }

    private func call(_ body: (OpaquePointer, Out) -> CmuxBrowserProfileState) -> Reply {
        handle.withLock { held in
            guard let held else { return Reply(object: ["error": "freed"], state: "closed") }
            var out: UnsafeMutablePointer<CChar>?
            let state = body(held.pointer, &out)
            return Self.reply(out, state: Self.name(state))
        }
    }

    private func call(_ input: Data?, _ body: (OpaquePointer, UnsafePointer<UInt8>?, Int, Out) -> CmuxBrowserProfileState) -> Reply {
        handle.withLock { held in
            guard let held else { return Reply(object: ["error": "freed"], state: "closed") }
            var out: UnsafeMutablePointer<CChar>?
            let state: CmuxBrowserProfileState
            if let input {
                state = input.withUnsafeBytes { body(held.pointer, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &out) }
            } else {
                state = body(held.pointer, nil, 0, &out)
            }
            return Self.reply(out, state: Self.name(state))
        }
    }

    private static func reply(_ out: UnsafeMutablePointer<CChar>?, state: String) -> Reply {
        defer { cmux_browser_profile_string_free(out) }
        let object = out.flatMap { try? JSONSerialization.jsonObject(with: Data(bytes: $0, count: strlen($0))) as? [String: Any] }
        return Reply(object: object ?? [:], state: object?["state"] as? String ?? state)
    }
    #else
    init?(identity: CEFProfileLifecycle.Identity) { return nil }

    private static var unavailable: Reply { Reply(object: ["error": "unavailable"], state: "closed") }
    func acquire() -> Reply { Self.unavailable }
    func waitForRelease(milliseconds: Int) -> Reply { Self.unavailable }
    func plan(_ engine: CEFProfileLifecycle.Engine) -> Reply { Self.unavailable }
    func beginMigration() -> Reply { Self.unavailable }
    func commit() -> Reply { Self.unavailable }
    func rollback() -> Reply { Self.unavailable }
    func recover() -> Reply { Self.unavailable }
    func open() -> Reply { Self.unavailable }
    @discardableResult func close(counts: [String: Int]?) -> Reply { Self.unavailable }
    var state: String { "closed" }
    func checkAfterOpen(counts: [String: Int]?) -> [String: Any]? { nil }
    @discardableResult func recordClear(profileFolder: String) -> Bool { false }

    /// Without the owner: quit, sleep and an update relaunch always, the others at Rust's intervals.
    static func flushDue(_ event: CEFProfileLifecycle.FlushEvent, since: Duration?) -> Bool {
        switch event {
        case .quit, .sleep, .updateRelaunch: true
        case .appResignActive: seconds(since) >= 30
        case .periodic: seconds(since) >= 300
        }
    }
    #endif

    private static func seconds(_ since: Duration?) -> UInt64 {
        since.map { UInt64(max(0, $0.components.seconds)) } ?? UInt64.max
    }

    private static func json(_ counts: [String: Int]?) -> Data? {
        counts.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
    }
}
