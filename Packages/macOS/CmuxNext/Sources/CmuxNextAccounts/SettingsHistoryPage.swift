public import CmuxNextActions
import struct CmuxNextDaemon.SettingsFileClient
public import CmuxNextPages
public import CmuxNextSettings
public import Foundation

/// The Settings page's Undo, Redo and Reset <card> on the daemon's durable settings history
/// (`settings-history-v1`, cmux-tui `cmux-config` history.rs; webviews/src/pages/settings/durableHistory.ts).
///
/// The page never calls the daemon's `settings.*` itself (cmux-tui page_access.rs gives a page none of
/// them). This host forwards `cmux.settings.history`, `.undo`, `.restore` and `.reset_group` to the
/// daemon's operations of the same name the way the app sends `settings.edit` (``DaemonSettingsFile``,
/// origin `user` first; when that is refused for a security setting, origin `app` once the person at this Mac
/// said yes), so the page's undo takes back a user-only row as the person's own edit
/// would. `cmux.settings.reset_keys` (a card that is no one schema group) is one `settings.edit` of
/// resets through ``SettingsController/resetSettings(_:by:)``: one history entry either way. A daemon
/// without the history answers `unknown_op`, and the page keeps its own undo stack.
@MainActor
public final class SettingsHistoryPage: PageProvider {
    public static let ops = ["cmux.settings.history", "cmux.settings.undo", "cmux.settings.restore",
                             "cmux.settings.reset_group", "cmux.settings.reset_keys"]

    /// `settings.history` as JSON, nil when the daemon cannot answer (``DaemonSettingsFile/history()``).
    private let read: @MainActor () async throws -> Data?
    /// A history write (``DaemonSettingsFile/historyWrite(_:params:idempotencyKey:origin:)``).
    private let write: @MainActor (_ operation: String, _ params: Data, _ idempotencyKey: String, _ origin: String) async throws -> Data?
    private let settings: SettingsController
    /// Who the call writes for (the Settings page is the person, ``SettingWriter/user``).
    private let writer: @MainActor (PageCallContext) -> SettingWriter
    /// The settings page's refusal of a call that may not write as the person.
    private let personOnly: PageError
    /// SECURITY: the settings page's check that the person at this Mac changes these settings (nil: any of them);
    /// it passes when none is a security setting, and throws the page's refusal.
    private let person: @MainActor (PageCallContext, [SettingDescriptor]?) async throws -> Void

    public init(read: @escaping @MainActor () async throws -> Data?,
                write: @escaping @MainActor (_ operation: String, _ params: Data, _ idempotencyKey: String, _ origin: String) async throws -> Data?,
                settings: SettingsController,
                writer: @escaping @MainActor (PageCallContext) -> SettingWriter, personOnly: PageError,
                person: @escaping @MainActor (PageCallContext, [SettingDescriptor]?) async throws -> Void) {
        self.read = read
        self.write = write
        self.settings = settings
        self.writer = writer
        self.personOnly = personOnly
        self.person = person
    }

    /// The page part over this daemon's settings owner (the home daemon's, as the app's writes go).
    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard Self.ops.contains(op) else { throw PageError.unknownOp(op) }
        if op == "cmux.settings.history" {
            guard let data = try await read() else { throw PageError.unknownOp(op) }
            return try JSONDecoder().decode(JSONValue.self, from: data)
        }
        let writer = self.writer(context)
        guard writer == .user else { throw personOnly }
        let key = params["idempotency_key"]?.stringValue ?? UUID().uuidString
        if op == "cmux.settings.reset_keys" {
            let descriptors = try (params["keys"]?.arrayValue ?? []).map { key in
                guard let id = key.stringValue, let descriptor = SettingsSchema.descriptor(for: CmuxConfigFile.keyPath(from: id)) else {
                    throw PageError(code: "cmux.settings.invalid", message: "\(String(describing: key)) is not a setting")
                }
                return descriptor
            }
            try await person(context, descriptors)
            do {
                try await SettingsPersonGate.proven(descriptors) { try await settings.resetSettings(descriptors, by: writer) }
            } catch {
                throw PageError.failed(error, code: "cmux.settings.history_refused")
            }
            return reply(keys: .array(descriptors.map { .string($0.id) }), revision: .null)
        }
        var fields: [String: JSONValue] = [:]
        for field in ["revision", "group"] { if let value = params[field] { fields[field] = value } }
        let answer: Data?
        do {
            answer = try await Self.personWrite(write, "settings." + op.dropFirst("cmux.settings.".count),
                                                JSONEncoder().encode(JSONValue.object(fields)), key) { try await person(context, $0) }
        } catch let refused as PageError {
            throw refused
        } catch {
            throw PageError.failed(error, code: "cmux.settings.history_refused")
        }
        guard let answer else { throw PageError.unknownOp(op) }
        let written = try JSONDecoder().decode(JSONValue.self, from: answer)
        // The page reads the scope next; this load makes it current, as reset_all does.
        await settings.reload()
        return reply(keys: written["keys"] ?? .array([]), revision: written["history_revision"] ?? .null)
    }

    /// The page's mutation result (webviews ops.ts `HistoryMutationResult`): the host's load revision,
    /// and the daemon's revision of the recorded change, which `cmux.settings.restore` takes.
    private func reply(keys: JSONValue, revision: JSONValue) -> JSONValue {
        ["value": ["keys": keys], "revision": .string(String(settings.loadCount)), "history_revision": revision, "replayed": false]
    }
}

extension SettingsHistoryPage {
    /// SECURITY: one history write for the person. Only the daemon knows what an undo changes, so it goes as `user`
    /// first, which may change no security setting (cmux-tui `Origin::Claimed`); refused for one, `person` checks
    /// that the person at this Mac makes the change, and it goes as `app`, at the revision it was refused at: a
    /// change made meanwhile makes the daemon refuse it (`revision.conflict`), so it never undoes what nobody asked about.
    private static func personWrite(_ write: @MainActor (String, Data, String, String) async throws -> Data?, _ operation: String, _ params: Data,
                                    _ key: String, person: @MainActor ([SettingDescriptor]?) async throws -> Void) async throws -> Data? {
        do {
            return try await write(operation, params, key, "user")
        } catch {
            guard let refused = (error as? SettingUserOnly).map({ [$0.key] }) ?? SettingsFileClient.agentRefusedKeys(error) else { throw error }
            let rows = refused.compactMap { SettingsSchema.descriptor(for: CmuxConfigFile.keyPath(from: $0)) }
            // A key this app does not know: the person is asked about every setting.
            try await person(rows.count == refused.count ? rows : nil)
            var answered = try JSONDecoder().decode([String: JSONValue].self, from: params)
            answered["if_revision"] = SettingsFileClient.agentRefusedRevision(error).map(JSONValue.string)
            return try await write(operation, JSONEncoder().encode(answered), key + ".person", "app")
        }
    }

    /// The palette's Undo Settings Change (`settings.undo` in the action catalog): the settings
    /// history's undo of the newest change of any writer, as the action's origin (the person's run takes
    /// back a user-only row, and a security setting after `gate` asked them; an agent's run, as itself, may not).
    public static func bindUndo(into registry: ActionRegistry, gate: @escaping @MainActor () -> SettingsPersonGate?,
                                write: @escaping @Sendable (String, Data, String, String) async throws -> Data?) {
        registry.bindEffect("settings.undo", effect: { invocation in
            let origin = invocation.origin
            // action-wait-allow: the settings file is the daemon's; an undo shows only once its owner wrote the earlier text back
            return .waiting(.daemonEcho) {
                do {
                    let key = UUID().uuidString
                    let written = try await origin != .user ? write("settings.undo", Data("{}".utf8), key, origin.rawValue)
                        : SettingsHistoryPage.personWrite(write, "settings.undo", Data("{}".utf8), key) { settings in
                            guard let gate = gate() else { throw SettingsWriterDisconnected() }
                            try await gate.require(settings, by: .user)
                        }
                    return written == nil ? ActionWorkFailure(SettingsWriterDisconnected().description) : nil
                } catch {
                    return ActionWorkFailure(log: String(describing: error))
                }
            }
        })
    }
}
