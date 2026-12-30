public import CmuxNextDaemon
public import CmuxNextPages
public import CmuxNextSettings
import Foundation
import CmuxNextCompat

/// A value between a page and the session host (react-pages.md 1.1): params from the page's JSON
/// to the session host's, a result back, and a session host refusal as the page's error, its
/// code under `cmux.`.
public struct DaemonPageValue {
    public init() {}
    nonisolated public static func daemonJSON(_ value: CmuxNextSettings.JSONValue) -> CmuxNextDaemon.JSONValue {
        switch value {
        case .null: .null
        case .bool(let flag): .bool(flag)
        case .number(let number): .number(number)
        case .string(let text): .string(text)
        case .array(let items): .array(items.map(daemonJSON))
        case .object(let fields): .object(fields.mapValues(daemonJSON))
        }
    }

    nonisolated public static func pageJSON(_ value: CmuxNextDaemon.JSONValue) -> CmuxNextSettings.JSONValue {
        switch value {
        case .null: .null
        case .bool(let flag): .bool(flag)
        case .number(let number): .number(number)
        case .string(let text): .string(text)
        case .array(let items): .array(items.map(pageJSON))
        case .object(let fields): .object(fields.mapValues(pageJSON))
        }
    }

    public static func daemonParams(_ members: [String: CmuxNextSettings.JSONValue]) throws -> [String: CmuxNextDaemon.JSONValue] {
        members.mapValues(daemonJSON)
    }

    public static func pageValue(_ value: CmuxNextDaemon.JSONValue) throws -> CmuxNextSettings.JSONValue {
        pageJSON(value)
    }

    public static func pageError(_ error: DaemonError) -> PageError {
        switch error {
        case .command(_, let message, let code, let details, let retryable):
            let pageCode = code.map { $0.hasPrefix("cmux.") ? $0 : "cmux." + $0 } ?? "cmux.daemon.failed"
            return PageError(code: pageCode, message: message, retryable: retryable ?? false,
                             details: details.flatMap { try? pageValue($0) })
        case .notConnected, .connectionClosed, .daemonShutdown:
            return PageError(code: "cmux.protocol.closed", message: error.description, retryable: true)
        case .timedOut:
            return PageError(code: "cmux.protocol.timeout", message: error.description, retryable: true)
        default:
            return PageError(code: "cmux.daemon.failed", message: error.description)
        }
    }
}
