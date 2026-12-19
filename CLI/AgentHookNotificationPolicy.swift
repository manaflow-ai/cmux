import CmuxSettings
import Foundation

enum AgentHookNotificationStatus: String, Codable {
    case idle
    case needsInput
    case error
}

/// Category tag the app uses to gate agent notifications by user config.
/// Serialized into the `notify_target_async` payload's optional meta segment.
enum AgentHookNotifyCategory: String {
    case turnComplete = "turn-complete"
    case needsPermission = "needs-permission"
    case idleReminder = "idle-reminder"
    case other

    var soundAlertType: NotificationSoundAlertType? {
        switch self {
        case .turnComplete: return .turnDone
        case .needsPermission, .idleReminder: return .needsInput
        case .other: return nil
        }
    }

    /// Legacy delimiter-safe meta segment: `c=<category>;p=<0|1>`. The
    /// contextual overload below adds the agent and alert identity.
    func metaSegment(pending: Bool) -> String? {
        metaSegment(pending: pending, agentKind: nil, isSubagent: nil)
    }

    /// Extended meta segment carrying optional agent-event context for the
    /// app's notification-policy hooks:
    /// `c=<category>;p=<0|1>[;a=<agent-kind>][;n=<0|1>][;k=<uuid>]` (canonical
    /// field order; `a=` is the case-preserving registry identifier, `n=` marks a
    /// nested subagent session, and `k=` is an opaque notification identity).
    /// An agent kind or correlation key that fails validation is dropped rather
    /// than risking the app-side parser folding the whole meta back into the
    /// body.
    func metaSegment(
        pending: Bool,
        agentKind: String?,
        isSubagent: Bool?,
        correlationKey: String? = nil
    ) -> String? {
        guard self != .other else { return nil }
        var segment = "c=\(rawValue);p=\(pending ? 1 : 0)"
        if let agentKind, Self.isValidAgentKindTag(agentKind) {
            segment += ";a=\(agentKind)"
        }
        if let isSubagent {
            segment += ";n=\(isSubagent ? 1 : 0)"
        }
        if let correlationKey, Self.isValidCorrelationKey(correlationKey) {
            segment += ";k=\(UUID(uuidString: correlationKey)?.uuidString.lowercased() ?? correlationKey)"
        }
        return segment
    }

    /// Mirror of the app-side `AgentNotificationMeta` slug grammar: 1-64 ASCII
    /// characters of `[A-Za-z0-9._-]`, excluding `.` and `..`. Both sides must
    /// agree exactly or the app folds the meta back into the notification body.
    static func isValidAgentKindTag(_ value: String) -> Bool {
        NotificationSoundOverrideContext.isValidAgentID(value)
    }

    func metaSegment(
        pending: Bool,
        agentID: String,
        alertType: NotificationSoundAlertType? = nil,
        isSubagent: Bool? = nil,
        correlationKey: String? = nil
    ) -> String? {
        let resolvedAlertType: NotificationSoundAlertType?
        switch self {
        case .turnComplete: resolvedAlertType = alertType ?? .turnDone
        case .needsPermission, .idleReminder: resolvedAlertType = alertType ?? .needsInput
        case .other: resolvedAlertType = alertType
        }
        guard let resolvedAlertType,
              let context = NotificationSoundOverrideContext(
                  agentID: agentID,
                  alertType: resolvedAlertType
              ),
              (self == .other
                ? resolvedAlertType == .errorStalled
                : soundAlertType == resolvedAlertType) else {
            return nil
        }
        var segment = "c=\(rawValue);p=\(pending ? 1 : 0);a=\(context.agentID)"
        if let isSubagent {
            segment += ";n=\(isSubagent ? 1 : 0)"
        }
        segment += ";s=\(context.alertType.rawValue)"
        if let correlationKey, Self.isValidCorrelationKey(correlationKey) {
            segment += ";k=\(UUID(uuidString: correlationKey)?.uuidString.lowercased() ?? correlationKey)"
        }
        return segment
    }

    /// Correlation keys are opaque UUIDs used only to clear one notification.
    static func isValidCorrelationKey(_ value: String) -> Bool {
        UUID(uuidString: value) != nil
    }
}

struct AgentHookNotificationSummary {
    let subtitle: String
    let body: String
    let status: AgentHookNotificationStatus?
    let isFallback: Bool
    /// Which user-facing notification setting gates this alert, decided by the
    /// classifier alongside subtitle/status so "Permission" and "Waiting" cues
    /// (both `.needsInput`) gate under their own settings. `.other` is the
    /// deliberate ungated always-deliver category, reserved for errors.
    var notifyCategory: AgentHookNotifyCategory
}

enum AgentHookNotificationClassifier {
    static func classify(
        displayName: String,
        signal: String,
        message: String,
        isFallback: Bool,
        neutralErrorBody: String? = nil
    ) -> AgentHookNotificationSummary {
        let lower = "\(signal) \(message)".lowercased()
        if lower.contains("permission") || lower.contains("approve") || lower.contains("approval") || lower.contains("permission_prompt") {
            let body = message.isEmpty
                ? String(localized: "agent.generic.notification.body.approvalNeeded", defaultValue: "Approval needed")
                : message
            return AgentHookNotificationSummary(
                subtitle: String(localized: "agent.generic.notification.subtitle.permission", defaultValue: "Permission"),
                body: truncate(body, maxLength: 180),
                status: .needsInput,
                isFallback: isFallback,
                notifyCategory: .needsPermission
            )
        }
        if containsFailureCue(signal.lowercased()) || containsFailureCue(message.lowercased()) {
            let body = message.isEmpty
                ? (neutralErrorBody ?? String.localizedStringWithFormat(
                    String(localized: "agent.generic.notification.body.reportedError", defaultValue: "%@ reported an error"),
                    displayName
                ))
                : message
            return AgentHookNotificationSummary(
                subtitle: String(localized: "agent.generic.notification.subtitle.error", defaultValue: "Error"),
                body: truncate(body, maxLength: 180),
                status: .error,
                isFallback: isFallback,
                notifyCategory: .other
            )
        }
        if containsCompletionCue(lower) {
            let body = message.isEmpty
                ? String(localized: "agent.generic.notification.body.taskCompleted", defaultValue: "Task completed")
                : message
            return AgentHookNotificationSummary(
                subtitle: String(localized: "agent.generic.notification.subtitle.completed", defaultValue: "Completed"),
                body: truncate(body, maxLength: 180),
                status: .idle,
                isFallback: isFallback,
                notifyCategory: .turnComplete
            )
        }
        if containsWaitingCue(lower) {
            let body = message.isEmpty
                ? String(localized: "agent.generic.notification.body.waitingForInput", defaultValue: "Waiting for input")
                : message
            return AgentHookNotificationSummary(
                subtitle: String(localized: "agent.generic.notification.subtitle.waiting", defaultValue: "Waiting"),
                body: truncate(body, maxLength: 180),
                status: .needsInput,
                isFallback: isFallback,
                notifyCategory: .idleReminder
            )
        }
        if !message.isEmpty {
            return AgentHookNotificationSummary(
                subtitle: String(localized: "agent.generic.notification.subtitle.attention", defaultValue: "Attention"),
                body: truncate(message, maxLength: 180),
                status: nil,
                isFallback: isFallback,
                notifyCategory: .idleReminder
            )
        }
        // No usable message and no matching cue: nothing is fabricated. The
        // empty body tells callers to reuse a stored summary or skip the
        // banner, and the nil status makes no lifecycle claim — the old
        // "%@ needs your attention" needs-input fallback is deliberately
        // gone (semantic journal events carry state now).
        return AgentHookNotificationSummary(
            subtitle: String(localized: "agent.generic.notification.subtitle.attention", defaultValue: "Attention"),
            body: "",
            status: nil,
            isFallback: true,
            notifyCategory: .idleReminder
        )
    }

    static func isGrokInternalSessionNotification(_ message: String) -> Bool {
        let lowercasedMessage = message.lowercased()
        return lowercasedMessage.hasPrefix("sessionnotification {")
            || lowercasedMessage.contains("hookexecution {")
            || lowercasedMessage.contains("event_name: user_prompt_submit")
            || lowercasedMessage.contains(#""event_name":"user_prompt_submit""#)
    }

    /// Returns true only for the provider's structured idle reminder marker.
    /// Prose such as "waiting for input" remains a real attention request.
    static func isStructuredIdleReminder(_ object: [String: Any]?) -> Bool {
        guard let object else { return false }
        let nestedObjects = [
            object,
            object["notification"] as? [String: Any],
            object["data"] as? [String: Any],
            object["extra"] as? [String: Any],
        ].compactMap { $0 }
        return nestedObjects.contains { candidate in
            ["notification_type", "notificationType", "reason"].contains { key in
                guard let value = candidate[key] as? String else { return false }
                return value.caseInsensitiveCompare("idle_prompt") == .orderedSame
            }
        }
    }

    static func isGrokGenericTurnCompletion(_ message: String) -> Bool {
        message.range(
            of: #"^turn complete(?:d)? in \d+(?:\.\d+)?s\.?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    static func containsCompletionCue(_ lowercasedText: String) -> Bool {
        notificationCueTokens(lowercasedText).contains { token in
            token == "done"
                || token == "succeed"
                || token == "succeeded"
                || token.hasPrefix("complet")
                || token.hasPrefix("finish")
                || token.hasPrefix("success")
        }
    }

    /// A failure word doesn't count when its clause negates it ("no test
    /// failures remain", "this is not an error") or says it was fixed or
    /// resolved ("the failures I hit were fixed", "the failures are resolved"),
    /// so a successful summary isn't shown as an error.
    static func containsFailureCue(_ lowercasedText: String) -> Bool {
        failureClauses(lowercasedText).contains { clause in
            let tokens = notificationCueTokens(clause)
            let resolutions = failureResolutions(in: tokens)
            return tokens.indices.contains { index in
                guard isFailureToken(tokens[index]) else {
                    return false
                }
                return !isFailureNegated(tokens, at: index)
                    && resolutions[index] == .none
            }
        }
    }

    private static func failureClauses(_ lowercasedText: String) -> [String] {
        var clauses: [String] = []
        var currentClause = ""
        var index = lowercasedText.startIndex
        while index < lowercasedText.endIndex {
            let char = lowercasedText[index]
            if (char == "(" || char == "["),
               let (inner, afterClose) = matchingParentheticalAlternative(in: lowercasedText, openAt: index) {
                currentClause.append(" ")
                currentClause.append(contentsOf: inner)
                currentClause.append(" ")
                index = afterClose
                continue
            }
            let isDashSeparator: Bool = {
                guard char == "-" else { return false }
                let prevIsWordChar = index > lowercasedText.startIndex
                    && isClauseWordChar(lowercasedText[lowercasedText.index(before: index)])
                let nextIndex = lowercasedText.index(after: index)
                let nextIsWordChar = nextIndex < lowercasedText.endIndex
                    && isClauseWordChar(lowercasedText[nextIndex])
                return !(prevIsWordChar && nextIsWordChar)
            }()
            if char.isNewline || ".,;:!?—–|()[]".contains(char) || isDashSeparator {
                if !currentClause.isEmpty {
                    clauses.append(currentClause)
                    currentClause = ""
                }
            } else {
                currentClause.append(char)
            }
            index = lowercasedText.index(after: index)
        }
        if !currentClause.isEmpty {
            clauses.append(currentClause)
        }
        return clauses
    }

    /// Keeps parenthetical alternatives like "No errors (or failures) remain."
    /// attached to the enclosing clause while still splitting separate
    /// assertions like "No errors (build failed)."
    private static func matchingParentheticalAlternative(
        in lowercasedText: String,
        openAt openIndex: String.Index
    ) -> (Substring, String.Index)? {
        let openChar = lowercasedText[openIndex]
        let closeChar: Character = openChar == "(" ? ")" : "]"
        let innerStart = lowercasedText.index(after: openIndex)
        var cursor = innerStart
        while cursor < lowercasedText.endIndex {
            let char = lowercasedText[cursor]
            if char == closeChar {
                let inner = lowercasedText[innerStart..<cursor]
                let innerTokens = notificationCueTokens(String(inner))
                guard let first = innerTokens.first, first == "or" || first == "nor" else {
                    return nil
                }
                return (inner, lowercasedText.index(after: cursor))
            }
            if char.isNewline || ".,;:!?—–|()[]".contains(char) {
                return nil
            }
            cursor = lowercasedText.index(after: cursor)
        }
        return nil
    }

    private static func isClauseWordChar(_ char: Character) -> Bool {
        char.isLetter || char.isNumber
    }

    private static func isFailureToken(_ token: Substring) -> Bool {
        token.contains("error") || token.contains("failed")
            || token.contains("failure") || token.contains("exception")
    }

    private static func isContractionNegator(_ tokens: [Substring], at index: Int) -> Bool {
        tokens[index] == "t"
            && index > 0
            && negatedContractionPrefixes.contains(tokens[index - 1])
    }

    private static func isFailureNegated(_ tokens: [Substring], at index: Int) -> Bool {
        guard index > 0 else { return false }

        // Direct negation of the failure phrase itself ("this is not an error",
        // "isn't a failure", "has not failed") without catching phrases like
        // "file not found error".
        var cursor = index - 1
        while cursor >= 0, failureNegationDeterminers.contains(tokens[cursor]) {
            cursor -= 1
        }
        if cursor >= 0, tokens[cursor] == "not" || isContractionNegator(tokens, at: cursor) {
            return true
        }

        // "nothing failed", "none failed", "none of the tests failed".
        if tokens[index] == "failed" {
            if tokens[index - 1] == "nothing" || tokens[index - 1] == "none" {
                return true
            }
            let noneStart = max(0, index - 4)
            if noneStart < index - 1 {
                for pos in noneStart..<(index - 1) where tokens[pos] == "none" && tokens[pos + 1] == "of" {
                    let intervening = tokens[(pos + 2)..<index]
                    if !intervening.contains(where: { negationClauseBreakers.contains($0) || isFailureToken($0) }) {
                        return true
                    }
                }
            }
        }

        // "no open test failures", "without errors", "never failed".
        let windowStart = max(0, index - 3)
        for pos in stride(from: index - 1, through: windowStart, by: -1) {
            let candidate = tokens[pos]
            if negationClauseBreakers.contains(candidate) {
                break
            }
            if failureNegators.contains(candidate) {
                return true
            }
        }
        return false
    }

    private enum FailureResolution {
        case none
        case singular
        case plural
    }

    /// Computes resolution state for every failure token in a clause in a
    /// single O(n) right-to-left pass, avoiding repeated suffix scans across
    /// coordinated failure chains.
    private static func failureResolutions(in tokens: [Substring]) -> [FailureResolution] {
        var resolutions = Array(repeating: FailureResolution.none, count: tokens.count)
        for index in stride(from: tokens.count - 1, through: 0, by: -1) {
            guard isFailureToken(tokens[index]) else { continue }

            // Partial failure subjects ("some failures were fixed", "only one
            // error was fixed", "one of the test failures was fixed") still
            // leave failures open.
            var hasPartialPrefix = false
            var hasStandalonePrefixVerb = false
            for pos in stride(from: index - 1, through: 0, by: -1) {
                let token = tokens[pos]
                if resolutionClauseConjunctions.contains(token) || isFailureToken(token) {
                    break
                }
                if partialResolutionModifiers.contains(token)
                    || (token == "one" && pos + 1 < index && tokens[pos + 1] == "of")
                    || (token == "not" && pos + 1 < index
                        && (tokens[pos + 1] == "all" || tokens[pos + 1] == "every" || tokens[pos + 1] == "both")) {
                    hasPartialPrefix = true
                    break
                }
                if coordinationPrefixVerbs.contains(token) {
                    hasStandalonePrefixVerb = true
                }
            }
            if hasPartialPrefix {
                continue
            }

            let direct = directFailureResolution(tokens, at: index)
            if direct != .none {
                resolutions[index] = direct
                continue
            }

            // Coordinated failure nouns sharing one resolution ("All errors and
            // failures have been resolved.", "The build error and lint error
            // were fixed."), without letting a failed-verb clause or an
            // independent clause ("There is still a build error and the
            // exception handler is now fixed.") piggyback on a later fix.
            guard !hasStandalonePrefixVerb,
                  !tokens[index].contains("failed"),
                  index + 2 < tokens.count else {
                continue
            }
            let conjunction = tokens[index + 1]
            guard conjunction == "and" || conjunction == "or" else { continue }
            let searchEnd = min(tokens.count, index + 5)
            for nextIndex in (index + 2)..<searchEnd {
                let candidate = tokens[nextIndex]
                if resolutionClauseConjunctions.contains(candidate)
                    || partialResolutionModifiers.contains(candidate)
                    || resolutionNegators.contains(candidate)
                    || coordinationPrefixVerbs.contains(candidate)
                    || candidate == "all"
                    || isContractionNegator(tokens, at: nextIndex) {
                    break
                }
                if isFailureToken(candidate) {
                    if !candidate.contains("failed") {
                        let nextResolution = resolutions[nextIndex]
                        if conjunction == "and" {
                            if nextResolution == .plural {
                                resolutions[index] = .plural
                            }
                        } else if nextResolution != .none {
                            resolutions[index] = nextResolution
                        }
                    }
                    break
                }
            }
        }
        return resolutions
    }

    private static func directFailureResolution(_ tokens: [Substring], at index: Int) -> FailureResolution {
        guard index + 1 < tokens.count else { return .none }
        var auxiliaryNumber: FailureResolution = .none
        var inRelativeClause = false
        for pos in (index + 1)..<tokens.count {
            let token = tokens[pos]
            if resolutionClauseConjunctions.contains(token)
                || isFailureToken(token)
                || partialResolutionModifiers.contains(token)
                || resolutionNegators.contains(token)
                || isContractionNegator(tokens, at: pos) {
                return .none
            }
            if token == "that" || token == "which" || token == "who" {
                inRelativeClause = true
            }
            if token == "are" || token == "were" || token == "have" || token == "had" {
                auxiliaryNumber = .plural
            } else if token == "is" || token == "was" || token == "has" {
                auxiliaryNumber = .singular
            }
            if (token == "fixed" || token == "resolved"),
               failureFixedQualifiers.contains(tokens[pos - 1]) {
                let partiallyFixedAfter = pos + 1 < tokens.count
                    && partialResolutionModifiers.contains(tokens[pos + 1])
                if !partiallyFixedAfter {
                    if inRelativeClause {
                        return .singular
                    }
                    let qualifier = tokens[pos - 1]
                    if qualifier == "are" || qualifier == "were" {
                        return .plural
                    }
                    if qualifier == "is" || qualifier == "was" {
                        return .singular
                    }
                    return auxiliaryNumber == .plural ? .plural : .singular
                }
            }
        }
        return .none
    }

    private static let failureNegators: Set<Substring> = ["no", "without", "never"]
    private static let failureNegationDeterminers: Set<Substring> = ["a", "an", "the", "any"]
    private static let negatedContractionPrefixes: Set<Substring> = [
        "isn", "aren", "wasn", "weren",
        "hasn", "haven", "hadn",
        "didn", "doesn", "don",
        "can", "couldn", "won", "wouldn", "shouldn",
    ]
    private static let negationClauseBreakers: Set<Substring> = [
        "and", "but", "so", "because", "when", "while", "if", "then",
        "after", "before", "since", "yet", "though", "although", "whereas",
        "where", "until", "unless",
    ]
    private static let failureFixedQualifiers: Set<Substring> = ["is", "are", "was", "were", "been", "now"]
    private static let resolutionClauseConjunctions: Set<Substring> = [
        "and", "but", "or", "while", "yet", "so", "because", "though",
        "although", "whereas", "if", "when", "after", "before", "since",
        "once", "unless", "until",
    ]
    private static let resolutionNegators: Set<Substring> = ["not", "no", "never", "cannot", "cant", "neither"]
    private static let coordinationPrefixVerbs: Set<Substring> = [
        "is", "are", "was", "were", "has", "have", "had",
        "still", "remain", "remains", "remained", "exist", "exists",
        "hit", "saw", "got", "occurred", "happened",
    ]
    private static let partialResolutionModifiers: Set<Substring> = [
        "some", "only", "half", "most", "several", "few",
        "partially", "partly", "incompletely",
    ]

    static func containsWaitingCue(_ lowercasedText: String) -> Bool {
        let tokens = notificationCueTokens(lowercasedText)
        for (index, token) in tokens.enumerated() {
            let previous = index > 0 ? tokens[index - 1] : nil
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            if token == "idle" {
                return true
            }
            if token == "wait" || token == "waiting" || token == "awaiting" {
                return true
            }
            if token == "prompt", previous == "idle" || previous == "input" || previous == "user" {
                return true
            }
            if token == "input" {
                if previous == "need" || previous == "needs" || previous == "needed"
                    || previous == "require" || previous == "requires" || previous == "required"
                    || previous == "request" || previous == "requests" || previous == "requested"
                    || previous == "wait" || previous == "waiting" || previous == "awaiting"
                    || previous == "user" || previous == "your"
                    || next == "needed" || next == "required" || next == "requested" {
                    return true
                }
            }
            if token == "question", lowercasedText.contains("?") || lowercasedText.contains("？") || tokens.contains(where: {
                $0 == "answer" || $0 == "respond" || $0 == "response" || $0 == "reply"
                    || $0 == "choose" || $0 == "confirm" || $0 == "continue"
            }) {
                return true
            }
        }
        return false
    }

    static func notificationCueTokens(_ lowercasedText: String) -> [Substring] {
        lowercasedText.split { !$0.isLetter && !$0.isNumber }
    }

    private static func truncate(_ value: String, maxLength: Int) -> String {
        guard value.count > maxLength else { return value }
        let index = value.index(value.startIndex, offsetBy: max(0, maxLength - 1))
        return String(value[..<index]) + "…"
    }
}

enum AgentHookNotificationPolicy {
    static let dedupeEligibleAgents: Set<String> = ["grok", "antigravity", "hermes-agent"]

    static func notificationTitle(
        agentName: String,
        displayName: String,
        surfaceTitle: String?,
        workspaceTitle: String? = nil
    ) -> String {
        if agentName == "claude",
           let workspaceTitle = workspaceTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !workspaceTitle.isEmpty,
           workspaceTitle.caseInsensitiveCompare(displayName) != .orderedSame {
            let format = String(
                localized: "cli.claude-hook.notification.title.withWorkspace",
                defaultValue: "%1$@ · %2$@"
            )
            return String(format: format, workspaceTitle, displayName)
        }
        guard agentName == "pi",
              let surfaceTitle = surfaceTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !surfaceTitle.isEmpty else {
            return displayName
        }
        if surfaceTitle.caseInsensitiveCompare(displayName) == .orderedSame
            || surfaceTitle.range(
                of: "\(displayName) · ",
                options: [.anchored, .caseInsensitive]
            ) != nil {
            return surfaceTitle
        }
        return "\(displayName) · \(surfaceTitle)"
    }

    /// Cursor invokes `beforeShellExecution` before its native permission
    /// evaluator and does not include that evaluator's decision in the hook
    /// payload. Its protocol does expose whether the command is sandboxed, so
    /// an explicit unsandboxed value is the only conservative candidate we can
    /// use to ask for the native prompt; it is not authoritative approval
    /// state (Cursor's allowlist and Run Everything decisions are internal).
    /// Missing or malformed values remain telemetry-only. Completion/failure
    /// handlers must correlate against the pending command record.
    /// Known local Run Everything, Shell(...) allow, and Shell(...) deny
    /// entries are filtered before this fallback because team/server policy and
    /// smart-mode decisions are not present in the hook payload.
    static func shouldRequestCursorNativeApproval(
        payload: [String: Any]?,
        approvalMode: String? = nil,
        allowedShellCommands: [String] = [],
        deniedShellCommands: [String] = []
    ) -> Bool {
        guard payload?["sandbox"] as? Bool == false else { return false }
        // Without a locally known allowlist mode there is no authoritative
        // signal that this callback is waiting. Keep the event telemetry-only
        // rather than manufacturing an uncorrelatable Needs input state.
        guard approvalMode == "allowlist",
              let command = payload?["command"] as? String,
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              command.utf8.count <= 8_192 else {
            return false
        }
        guard !deniedShellCommands.contains(where: {
            cursorShellAllowlistEntryMatches($0, command: command)
        }) else {
            return false
        }
        return !allowedShellCommands.contains {
            cursorShellAllowlistEntryMatches($0, command: command)
        }
    }

    private static func cursorShellAllowlistEntryMatches(
        _ entry: String,
        command: String
    ) -> Bool {
        let trimmedEntry = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedEntry.count >= 7, trimmedEntry.count <= 512,
              trimmedEntry.range(
                  of: #"^Shell\("#,
                  options: [.regularExpression, .caseInsensitive]
              ) != nil,
              trimmedEntry.last == ")" else {
            return false
        }
        let patternStart = trimmedEntry.index(trimmedEntry.startIndex, offsetBy: 6)
        let patternEnd = trimmedEntry.index(before: trimmedEntry.endIndex)
        let pattern = String(trimmedEntry[patternStart..<patternEnd])
        let normalizedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty, !normalizedCommand.isEmpty else { return false }

        let commandParts = normalizedCommand.split(
            maxSplits: 1,
            whereSeparator: { $0.isWhitespace }
        )
        let commandBase = commandParts.first.map(String.init) ?? ""
        let commandArguments = commandParts.count > 1 ? String(commandParts[1]) : ""

        if pattern.contains(":") {
            let components = pattern.split(
                separator: ":",
                maxSplits: 1,
                omittingEmptySubsequences: false
            )
            guard let basePattern = components.first.map(String.init),
                  let argumentPattern = components.dropFirst().first.map(String.init),
                  globMatches(basePattern, value: commandBase) else {
                return false
            }
            if !argumentPattern.contains("*"), !argumentPattern.contains("?") {
                return commandArguments == argumentPattern
                    || commandArguments.hasPrefix(argumentPattern + " ")
            }
            return globMatches(argumentPattern, value: commandArguments)
        }
        if !pattern.contains("*"), !pattern.contains("?") {
            // Cursor's Shell(prefix) form allows the prefix plus additional
            // arguments, so Shell(git status) matches git status --short.
            return normalizedCommand == pattern
                || normalizedCommand.hasPrefix(pattern + " ")
        }

        return globMatches(pattern, value: normalizedCommand)
    }

    private static func globMatches(_ pattern: String, value: String) -> Bool {
        guard pattern.utf8.count <= 512, value.utf8.count <= 8_192 else { return false }
        let patternScalars = Array(pattern.unicodeScalars)
        let valueScalars = Array(value.unicodeScalars)
        var patternIndex = 0
        var valueIndex = 0
        var lastStarIndex: Int?
        var valueAtLastStar = 0

        while valueIndex < valueScalars.count {
            if patternIndex < patternScalars.count,
               (patternScalars[patternIndex] == valueScalars[valueIndex]
                || patternScalars[patternIndex] == "?") {
                patternIndex += 1
                valueIndex += 1
            } else if patternIndex < patternScalars.count,
                      patternScalars[patternIndex] == "*" {
                lastStarIndex = patternIndex
                valueAtLastStar = valueIndex
                patternIndex += 1
            } else if let lastStarIndex {
                patternIndex = lastStarIndex + 1
                valueAtLastStar += 1
                valueIndex = valueAtLastStar
            } else {
                return false
            }
        }
        while patternIndex < patternScalars.count, patternScalars[patternIndex] == "*" {
            patternIndex += 1
        }
        return patternIndex == patternScalars.count
    }

    /// Redacts credentials in upstream error text before notifications or
    /// Feed show it. Unlike commands, paths and long identifiers such as model
    /// names stay readable because they are the useful part of the error.
    static func redactSensitiveErrorDetail(_ value: String) -> String {
        let boundedValue = value.utf8.count > 8_192
            ? String(decoding: value.utf8.prefix(8_191), as: UTF8.self) + "…"
            : value
        let patterns: [(pattern: String, replacement: String)] = [
            (#"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, "<email>"),
            (#"\b(?:gh[pousr]_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16})\b"#, "<token>"),
            (#"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{12,}"#, "Bearer <token>"),
            (#"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"#, "<token>"),
            (#"(?i)\b(?:x[-_])?(?:api[-_]?key|password|secret|token|authorization|cookie)\s*[:=]\s*(?:Bearer\s+)?(?:'[^']*'|\"[^\"]*\"|[^\s'\";&|,]+)"#, "<credential>:<token>"),
            (#"\b(?:sk|rk|sess)-[A-Za-z0-9._:-]{8,}\b"#, "<token>"),
        ]
        return patterns.reduce(boundedValue) { partial, entry in
            partial.replacingOccurrences(
                of: entry.pattern,
                with: entry.replacement,
                options: [.regularExpression, .caseInsensitive]
            )
        }
    }

    /// Redacts credentials before a command reaches durable hook state or UI.
    static func redactSensitiveCommand(_ value: String) -> String {
        let boundedValue = value.utf8.count > 8_192
            ? String(decoding: value.utf8.prefix(8_191), as: UTF8.self) + "…"
            : value
        let patterns: [(pattern: String, replacement: String)] = [
            (#"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, "<email>"),
            (#"(?:~|/)[^\s\"']+"#, "<path>"),
            (#"\b(?:gh[pousr]_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16})\b"#, "<token>"),
            (#"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{12,}"#, "Bearer <token>"),
            (#"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"#, "<token>"),
            (#"(?i)\b(?:authorization|proxy-authorization)\s*:\s*[^\s'\";&|]+(?:\s+[^\s'\";&|]+)*"#, "<credential>:<token>"),
            (#"(?i)\b(?:x[-_])?(?:api[-_]?key|password|secret|token|authorization|cookie)\s*:\s*(?:Bearer\s+)?(?:'[^']*'|\"[^\"]*\"|[^\s'\";&|]+)"#, "<credential>:<token>"),
            (#"(?i)(?:^|\s)--?[A-Za-z0-9]*(?:api[-_]?key|access[-_]?key|password|secret|token|authorization|cookie|passphrase)[A-Za-z0-9_-]*(?:=|\s+)(?:'[^']*'|\"[^\"]*\"|[^\s'\";&|]+)"#, " <credential>"),
            (#"(?i)--?(?:api[-_]?key|password|secret|token|authorization|cookie)(?:=|\s+)(?:'[^']*'|\"[^\"]*\"|[^\s'\";&|]+)"#, "<credential>=<token>"),
            (#"(?i)(?:^|\s)(?:-u|--user)(?:=|\s+)(?:'[^']*'|\"[^\"]*\"|[^\s'\";&|]+)"#, " <credential>"),
            (#"(?i)(?:^|\s)(?:--passphrase|--password|--pass|--auth|--credential)(?:=|\s+)(?:'[^']*'|\"[^\"]*\"|[^\s'\";&|]+)"#, " <credential>"),
            (#"(?i)(?:^|\s)(?:-pass|-a|-p)(?:=|\s+|(?=[^\s]))(?:'[^']*'|\"[^\"]*\"|[^\s'\";&|]+)"#, " <credential>"),
            (#"(?i)\b[A-Za-z_]*(?:api[_-]?key|password|secret|token|authorization|cookie)[A-Za-z0-9_]*\s*=\s*(?:'[^']*'|\"[^\"]*\"|[^\s;&|]+)"#, "<credential>=<token>"),
            (#"(?i)\b(?:api[_-]?key|password|secret|token|authorization|cookie)\s*=\s*[^\s;&|]+"#, "<credential>=<token>"),
            // Consume credential options and their values before generic token
            // matching can replace a token-like option name on its own.
            (#"\b(?:sk|rk|sess|token|key|secret|api[_-]?key)[A-Za-z0-9._:-]{8,}\b"#, "<token>"),
            (#"\b[A-Za-z0-9_-]{24,}\b"#, "<token>"),
        ]
        return patterns.reduce(boundedValue) { partial, entry in
            partial.replacingOccurrences(
                of: entry.pattern,
                with: entry.replacement,
                options: [.regularExpression, .caseInsensitive]
            )
        }
    }

    static let cursorNativeApprovalResponse = #"{"permission":"ask"}"#

    /// Returns Cursor's explicit CLI approval-mode override, when present.
    static func cursorApprovalModeOverride(arguments: [String]) -> String? {
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--" { break }
            let rawValue: String?
            if argument == "--mode", index + 1 < arguments.count {
                rawValue = arguments[index + 1]
                index += 2
            } else if argument.hasPrefix("--mode=") {
                rawValue = String(argument.dropFirst("--mode=".count))
                index += 1
            } else {
                index += 1
                continue
            }
            guard let rawValue else { continue }
            let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["allowlist", "auto-review", "unrestricted"].contains(normalized) {
                return normalized
            }
        }
        return nil
    }

    /// Stable per-session fingerprint. Grok 0.2.91 emits an identical generic
    /// "Tool permission requested" Notification for every tool step, even in
    /// auto-approve mode where nothing awaits the user; those repeats dedupe by
    /// body/status. Novel permission text still delivers because the body hash
    /// changes, and prompt-submit clears the store for a new turn.
    static func dedupeFingerprint(
        agentName: String,
        sessionId: String,
        status: AgentHookNotificationStatus?,
        category: AgentHookNotifyCategory,
        body: String
    ) -> String? {
        guard dedupeEligibleAgents.contains(agentName), !sessionId.isEmpty else {
            return nil
        }
        if status == .idle {
            return "idle-turn"
        }
        return "\(status?.rawValue ?? "attention"):\(stableHash(of: body))"
    }

    static func preservesDedupeAcrossSessionStart(agentName: String) -> Bool {
        agentName == "grok"
    }

    static func stableHash(of value: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }
}
