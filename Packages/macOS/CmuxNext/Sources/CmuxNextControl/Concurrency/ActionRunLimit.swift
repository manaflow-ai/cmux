import CmuxNextActions
import CmuxNextDaemon
import CmuxNextSettings
import Foundation

/// `action.run`'s limit for an action whose work outlasts the control-plane
/// deadline by design (nil: the method's own deadline).
enum ActionRunLimit {
    /// A keyed daemon create that asks again when its reply is late
    /// (`ActionDescriptor.waitsForKeyedCreate`, `NewFrontendBrowserTabRequest.send(on:)`):
    /// the retry budget plus one control-plane deadline for the last attempt,
    /// plus 1 s for the main-actor work queue and the echo, so the create
    /// answers or fails before the request.
    static let keyedCreate: Duration = NewFrontendBrowserTabRequest.lateReplyBudget + DaemonConnection.defaultRequestTimeout + .seconds(1)

    /// The time a network action's own work gets past its `timeoutMs` argument (`cloud exec --timeout-ms`): the
    /// Cloud API's HTTP request is 5 s longer than the command's limit, plus the app's work around it.
    static let timedWorkSlack: Duration = .seconds(10)

    /// `wait` is the request's `wait` param (nil: the default, which waits); `args` its `args`.
    static func limit(for action: ControlActionInfo, wait: Bool?, args: CmuxNextSettings.JSONValue? = nil) -> Duration? {
        if wait == true {
            // A run that waits for a person (an agent's cookie import consent) gets the longest limit.
            if action.waitsForPerson { return ActionDescriptor.personDeadline }
            // A network action the caller awaits (Connect to CodeRouter). One that takes a `timeoutMs`
            // (`cloud exec --timeout-ms 60000`) gets that time and its slack when it is longer: the 40 s
            // deadline once cut a 60 s command short.
            if action.waitsForResult {
                return max(ActionDescriptor.resultDeadline, timed(action, args).map { $0 + timedWorkSlack } ?? .zero)
            }
        }
        // A keyed create that asks again while its reply is late (a busy disk).
        if wait ?? true, action.waitsForKeyedCreate { return keyedCreate }
        return nil
    }

    /// The `timeoutMs` the run asks for, when the action takes one and it is a whole number of milliseconds (the
    /// CLI sends it as typed, `"60000"`). The catalog's range bounds it (1 to 300000 for `cloud exec`).
    static func timed(_ action: ControlActionInfo, _ args: CmuxNextSettings.JSONValue?) -> Duration? {
        // In any spelling the router takes (`timeout_ms`, `timeout-ms`), read as it reads one: a number, or its text
        // trimmed (ControlRouter+Validation `value`).
        guard let argument = action.arguments.first(where: { $0.name == "timeoutMs" }),
              let given = args?.objectValue?.first(where: { ControlRouter.foldedArgumentName($0.key) == "timeoutms" })?.value
        else { return nil }
        let typed = given.stringValue.flatMap { Int($0.trimmingCharacters(in: .whitespaces), radix: 10) }
        guard let ms = given.intValue ?? typed, ms >= 1 else { return nil }
        let bound = argument.range?.upperBound ?? ms
        return .milliseconds(min(ms, bound))
    }
}
