public import CmuxNextCloud
import Foundation

/// What a person reads for a failed Cloud API call. Keys live in Resources/Cloud.xcstrings with every app locale.
extension CloudStrings {
    /// A ``CloudAPIError`` as a person reads it. Nonisolated: the approvals
    /// route maps its failures off the main actor.
    nonisolated public static func apiErrorText(_ error: CloudAPIError) -> String {
        switch error {
        case .notSignedIn: signInFirst
        case .noBackend: localBackend
        // The path stays in the log (`description`): a person gets no raw API path.
        case .timedOut(CloudDaemon.machineNotAnswering): String(localized: "cloud.error.machineNotAnswering", defaultValue: "The Cloud machine didn't answer in time. It may still be starting.", table: "Cloud", bundle: .localizedModule)
        case .timedOut: apiTimedOut
        case .transport: apiUnreachable // the detail (the system's own text) stays in the log
        case .decoding: apiUnreadable
        // The server's own (localized) refusal, else the app's Pro copy.
        case let .planRequired(message, _, plan): message ?? (plan == "pro" ? proRequiredBody : error.text())
        case let .http(status, code, message, action, traceId):
            CloudAPIError.http(status: status, code: code, message: message,
                               action: action.flatMap { isCallerOnly($0) ? nil : $0 }, traceId: traceId)
                .text(trace: trace)
        }
    }

    /// Whether a server `action` is written for an API caller or the classic
    /// `cmux vm` CLI, not a person in this app: "Request the attach endpoint
    /// with transport …", "Run `cmux vm ls`". Such a failure shows its
    /// message and trace id without the action; the log keeps it.
    nonisolated static func isCallerOnly(_ action: String) -> Bool {
        ["cmux vm ", "attach endpoint"].contains { action.contains($0) }
    }

    /// The support reference after a Cloud server message.
    nonisolated static func trace(_ id: String) -> String {
        String(format: String(localized: "cloud.error.trace", defaultValue: "(trace %@)", table: "Cloud", bundle: .localizedModule), id)
    }

    nonisolated static var apiTimedOut: String {
        String(localized: "cloud.error.timedOutPlain", defaultValue: "cmux Cloud didn't answer in time. Try again.", table: "Cloud", bundle: .localizedModule)
    }

    nonisolated static var apiUnreachable: String {
        String(localized: "cloud.error.unreachablePlain", defaultValue: "Couldn't reach cmux Cloud. Check your network, then try again.", table: "Cloud", bundle: .localizedModule)
    }

    nonisolated static var apiUnreadable: String {
        String(localized: "cloud.error.unreadable", defaultValue: "cmux Cloud sent an answer this version of cmux can't read. Update cmux, then try again.",
               table: "Cloud", bundle: .localizedModule)
    }
}
