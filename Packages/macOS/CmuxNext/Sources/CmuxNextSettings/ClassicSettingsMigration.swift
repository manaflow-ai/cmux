import Foundation

/// Classic cmux settings that cmux-next reads under another key. Next adopts the
/// classic `cmux.json` as is on first launch (`CmuxConfigFile.prepareDefaultURL`),
/// so without this a classic key next renamed is silently ignored and the
/// upgrade loses that setting (hq#1870 parity audit, cx-iy8b7).
///
/// The table lives in Rust (cmux-config `migrations/classic.rs`, `migrate.classic`):
/// only renames with the same effect are listed, and a classic value next cannot
/// express stays where it is.
extension SettingsController {
    /// Moves each classic key Rust's `migrate.classic` names to its next key
    /// in one atomic write, once at launch. A value next accepts is written and
    /// the classic key dropped; a next key already set wins and the classic key
    /// is dropped; a classic value next can't express stays. Returns whether it wrote.
    @discardableResult
    public func migrateClassicSettings() async throws -> Bool {
        let root = try await file.value(at: []) ?? .object([:])
        let reply = try SettingsRust.call("migrate.classic", .object(["file": root]))
        let edits: [(path: [String], value: JSONValue?)] = (reply["edits"]?.arrayValue ?? []).map { edit in
            let value = edit["value"]
            return ((edit["path"]?.arrayValue ?? []).compactMap(\.stringValue), value == .null ? nil : value)
        }
        guard !edits.isEmpty else { return false }
        try await file.apply(edits)
        await reloadAfterWrite()
        return true
    }
}
