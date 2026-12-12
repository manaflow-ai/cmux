import CmuxFoundation
import Foundation
import OSLog

nonisolated private let agentHookDeliveryLogger = Logger(
    subsystem: "com.cmuxterm.cli",
    category: "AgentHookDelivery"
)

extension CMUXCLI {
    /// Chooses the live wrapper PID for Codex, or a trusted wrapper-provided / stale-repairing PID
    /// for Antigravity, while preserving legacy `mappedPID ?? inferredPID` precedence for other agents.
    ///
    /// An Antigravity mapping only wins while it still names the same process generation: a
    /// reused pid belongs to whatever process inherited the number, not to the agent session,
    /// so the mapping is dropped for the inferred owner instead.
    func preferredAgentHookEventPID(
        agentName: String,
        mappedPID: Int?,
        inferredPID: Int?,
        observedPID: Int? = nil,
        mappedIdentity: AgentPIDProcessIdentity? = nil
    ) -> Int? {
        if agentName == "codex" {
            return inferredPID ?? mappedPID
        }
        if agentName == "antigravity" {
            if let observedPID {
                return observedPID
            }
            if let mappedPID {
                guard let mappedProcessID = pid_t(exactly: mappedPID) else {
                    // A persisted value that cannot be a pid is never a live process.
                    return inferredPID
                }
                if mappedProcessID > 1 {
                    if let mappedIdentity {
                        if AgentPIDProcessIdentity(pid: mappedProcessID) == mappedIdentity {
                            return mappedPID
                        }
                        // The pid now belongs to a later process generation.
                        return inferredPID
                    }
                    if kill(mappedProcessID, 0) == 0 || errno == EPERM {
                        return mappedPID
                    }
                }
            }
            return inferredPID ?? mappedPID
        }
        return mappedPID ?? inferredPID
    }

    /// Reports a persistently throttled hook failure without serializing raw transport details.
    ///
    /// `failureKind` overrides the reported `underlying_error_type` with a
    /// stable, privacy-safe kind; otherwise it is the error's type, or
    /// `unresolved-target` when neither is given.
    func reportAgentHookFailure(
        stage: AgentHookFailureStage,
        agentName: String,
        sessionId: String,
        event: String,
        error: Error? = nil,
        failureKind: String? = nil,
        store: ClaudeHookSessionStore,
        telemetry: CLISocketSentryTelemetry,
        deadline: Date? = nil
    ) {
        let shortSessionId = String(sessionId.prefix(12))
        let errorType = failureKind
            ?? error.map { String(reflecting: type(of: $0)) }
            ?? "unresolved-target"
        let failureDescription: String
        switch stage {
        case .targetResolution:
            failureDescription = String.localizedStringWithFormat(
                String(
                    localized: "cli.agentHook.error.targetResolution",
                    defaultValue: "Agent hook target resolution failed for %@ %@."
                ),
                agentName,
                event
            )
        case .notificationDelivery:
            failureDescription = String.localizedStringWithFormat(
                String(
                    localized: "cli.agentHook.error.notificationDelivery",
                    defaultValue: "Agent hook notification delivery failed for %@ %@."
                ),
                agentName,
                event
            )
        case .journalAppend:
            failureDescription = String.localizedStringWithFormat(
                String(
                    localized: "cli.agentHook.error.journalAppend",
                    defaultValue: "Agent hook journal append failed for %@ %@."
                ),
                agentName,
                event
            )
        }
        let userInfo: [String: Any] = [
            NSLocalizedDescriptionKey: failureDescription,
            NSDebugDescriptionErrorKey: failureDescription,
            "underlying_error_type": errorType,
        ]
        let reportableError = NSError(
            domain: "com.cmuxterm.cli.agent-hook.\(stage.rawValue)",
            code: 1,
            userInfo: userInfo
        )
        let telemetryStage = "agent-hook-\(stage.rawValue)"
        let telemetryData: [String: Any] = [
            "agent": agentName,
            "hook_event": event,
            "has_session_id": !sessionId.isEmpty,
            "underlying_error_type": errorType,
            "failure_description": failureDescription,
        ]
        // Classify before claiming the durable slot. Expected lifecycle noise
        // must not suppress a later actionable failure for the same session.
        guard !telemetry.isExpectedFailure(
            stage: telemetryStage,
            error: reportableError,
            data: telemetryData,
            classificationError: error
        ) else {
            return
        }
        guard (try? store.claimAgentHookFailureReport(
            agentName: agentName,
            stage: stage.rawValue,
            sessionId: sessionId,
            deadline: deadline
        )) == true else {
            return
        }
        agentHookDeliveryLogger.error(
            "Agent hook failed stage=\(stage.rawValue, privacy: .public) event=\(event, privacy: .public) agent=\(agentName, privacy: .public) session=\(shortSessionId, privacy: .private(mask: .hash)) errorType=\(errorType, privacy: .private(mask: .hash)) description=\(failureDescription, privacy: .public)"
        )
        telemetry.captureError(
            stage: telemetryStage,
            error: reportableError,
            data: telemetryData,
            classificationError: error
        )
    }
}
