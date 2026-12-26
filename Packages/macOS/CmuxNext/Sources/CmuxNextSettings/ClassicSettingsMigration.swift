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
        // Each move ends with its classic key's removal; one the settings' owner refuses leaves that key where it is.
        var moves: [[(path: [String], value: JSONValue?)]] = [[]]
        for edit in reply["edits"]?.arrayValue ?? [] {
            let path = (edit["path"]?.arrayValue ?? []).compactMap(\.stringValue)
            let value = edit["value"].flatMap { $0 == .null ? JSONValue?.none : $0 }
            moves[moves.count - 1].append((path, value))
            if value == nil { moves.append([]) }
        }
        guard try await file.applyAccepted(moves.filter { !$0.isEmpty }) > 0 else { return false }
        await reloadAfterWrite()
        return true
    }
}
