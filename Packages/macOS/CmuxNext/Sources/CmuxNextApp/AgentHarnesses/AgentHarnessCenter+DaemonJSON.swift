import CmuxNextDaemon
import CmuxNextSettings

nonisolated extension CmuxNextSettings.JSONValue {
    /// The same value in the daemon client's JSON type, case by case: no encode and decode, so an answer of the
    /// harness center (its health rows, the model catalog) goes to a reader of daemon JSON at no parse cost.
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
