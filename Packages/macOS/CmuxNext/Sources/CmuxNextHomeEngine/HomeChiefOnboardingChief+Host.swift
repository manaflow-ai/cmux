import CmuxNextDaemon
public import CmuxNextSettings

nonisolated extension CmuxNextSettings.JSONValue {
    /// The same value in the daemon client's JSON type, case by case: no encode and no decode, so an answer of the
    /// app's harness center (its health rows, the model catalog) reaches the startup check at no parse cost.
    var daemonValue: CmuxNextDaemon.JSONValue {
        switch self {
        case .null: .null
        case .bool(let value): .bool(value)
        case .number(let value): .number(value)
        case .string(let value): .string(value)
        case .array(let values): .array(values.map(\.daemonValue))
        case .object(let fields): .object(fields.mapValues(\.daemonValue))
        }
    }
}

extension HomeChiefOnboardingChief {
    /// Meet Chief's Chief for the app, whose harness center answers in the settings' JSON type. The startup check
    /// reads `models` and `health(false)` (the daemon's last check: no Keychain prompt, no chat turn); the recheck
    /// on coming back to cmux asks `health(true)`, a new check.
    /// - Parameters:
    ///   - source: The brain that answers this Chief.
    ///   - models: This Mac's model catalog (`_acpmux/models`); nil or a throw when it could not be read.
    ///   - health: The harness health rows (`_acpmux/harness/health`), from a new check when its argument is true.
    ///   - keep: Stores Chief's greeting as the chat's first messages, before the person's first message goes.
    ///   - rename: Renames the Chief; nil when the name was saved, else why not.
    public convenience init(source: any HomeChiefEngineSource,
                            models: @escaping @MainActor () async throws -> CmuxNextSettings.JSONValue?,
                            health: @escaping @MainActor (_ fresh: Bool) async throws -> [CmuxNextSettings.JSONValue]?,
                            keep: @escaping @MainActor ([String]) async -> Void,
                            rename: @escaping @MainActor (String) async -> HomeChiefRenameFailure?) {
        self.init(source: source, catalog: { try? await models()?.daemonValue }, health: { try? await health(false)?.map(\.daemonValue) },
                  keep: keep, rename: rename)
        freshHealth = { try? await health(true)?.map(\.daemonValue) }
    }
}
