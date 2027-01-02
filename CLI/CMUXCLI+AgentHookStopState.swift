import Foundation
import CmuxAgentJournal

extension CMUXCLI {
    /// Preserves a same-turn needs-input phase when a completion Stop follows
    /// a question or approval notification.
    static func stopPreservesNeedsInput(
        mapped: ClaudeHookSessionRecord?,
        inputTurnID: String?,
        terminationReason: String? = nil
    ) -> Bool {
        AgentNeedsInputStopContext(
            runtimePhase: mapped?.runtimeStatus.flatMap { AgentLifecyclePhase(rawValue: $0.rawValue) },
            activePromptDepth: mapped?.activePromptDepth ?? 0,
            activePromptTurnIDs: mapped?.activePromptTurnIds ?? [],
            activePromptTurnID: mapped?.activePromptTurnId,
            lastPromptTurnID: mapped?.lastPromptTurnId,
            inputTurnID: inputTurnID,
            terminationReason: terminationReason
        ).shouldPreserveNeedsInput
    }

    /// Antigravity fires `PreInvocation` before every model call within a
    /// single turn (`invocationNum: 0, 1, 2, ...`) and fires `Stop` once when
    /// the turn completes, so prompt depth for a session must stay bounded to
    /// one active prompt rather than nesting per invocation.
    static func usesSinglePromptDepth(agentName: String) -> Bool {
        agentName == "antigravity"
    }

    /// Returns whether a payload is a continuation Antigravity `PreInvocation`
    /// (`invocationNum > 0`) inside an already-active running turn.
    static func shouldSkipAntigravityContinuationPreInvocation(
        agentName: String,
        rawObject: [String: Any]?,
        mapped: ClaudeHookSessionRecord?
    ) -> Bool {
        guard agentName == "antigravity",
              mapped?.runtimeStatus == .running,
              (mapped?.activePromptDepth ?? 0) > 0,
              mapped?.turnSettled != true,
              let invocationNum = antigravityInvocationNumber(in: rawObject) else {
            return false
        }
        return invocationNum > 0
    }

    /// Preserves the turn diff baseline across continuation Antigravity
    /// `PreInvocation` callbacks (such as resuming after a `needsInput`
    /// approval or a `fullyIdle: false` Stop) so `cmux diff --last-turn`
    /// keeps edits made earlier in the same turn, while recapturing a fresh
    /// baseline once a turn has genuinely settled to idle.
    static func shouldSkipTurnDiffBaselineRecapture(
        agentName: String,
        rawObject: [String: Any]?,
        activePromptDepth: Int,
        mapped: ClaudeHookSessionRecord?
    ) -> Bool {
        guard agentName == "antigravity" else {
            return false
        }
        let invocationNum = antigravityInvocationNumber(in: rawObject)
        if activePromptDepth > 0 && mapped?.turnSettled != true {
            if let invocationNum {
                return invocationNum > 0
            }
            return true
        }
        if mapped?.runtimeStatus == .running, let invocationNum {
            return invocationNum > 0
        }
        return false
    }

    /// Copies a valid Antigravity `invocationNum` / `invocation_num` counter
    /// into a compacted hook payload so queued delivery keeps continuation
    /// detection working when large payloads are truncated.
    static func preserveAntigravityInvocationNumber(
        from source: [String: Any],
        into destination: inout [String: Any]
    ) {
        if let invocationNum = antigravityInvocationNumber(in: source) {
            destination["invocationNum"] = invocationNum
        }
    }

    private static func antigravityInvocationNumber(in rawObject: [String: Any]?) -> Int? {
        guard let rawObject else { return nil }
        for key in ["invocationNum", "invocation_num"] {
            guard let raw = rawObject[key] else { continue }
            if let number = raw as? NSNumber,
               CFGetTypeID(number) != CFBooleanGetTypeID() {
                if CFNumberIsFloatType(number) {
                    if let exact = Int(exactly: number.doubleValue) {
                        return exact
                    }
                    continue
                }
                return number.intValue
            }
            if let string = raw as? String,
               let parsed = Int(string.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return parsed
            }
        }
        return nil
    }
}
