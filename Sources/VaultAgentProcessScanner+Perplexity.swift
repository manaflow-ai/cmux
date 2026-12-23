import CMUXAgentLaunch
import Foundation

extension RestorableAgentSessionIndex {
    static func processDetectedPerplexitySnapshots(
        processSnapshot: CmuxTopProcessSnapshot,
        capturedAt: TimeInterval,
        fileManager: FileManager,
        scopedProcessIDsByPanelKey: [PanelKey: Set<Int>],
        processArgumentsProvider: (Int) -> CmuxTopProcessArguments?,
        interactiveStdioProbe: (Int) -> Bool = processHasInteractiveTerminalStdio,
        homeDirectory: String = NSHomeDirectory()
    ) -> [PanelKey: ProcessDetectedSnapshotEntry] {
        let resolver = PerplexitySessionResolver()
        var results: [PanelKey: ProcessDetectedSnapshotEntry] = [:]

        for process in processSnapshot.cmuxScopedProcesses() {
            // Identity comes strictly from the kernel-reported executable path:
            // argv[0] and CMUX_AGENT_LAUNCH_KIND are user-controlled and must
            // not decide what gets relaunched.
            guard process.isTerminalForegroundProcessGroup,
                  let workspaceID = process.cmuxWorkspaceID,
                  let surfaceID = process.cmuxSurfaceID,
                  let rawExecutablePath = process.path?.trimmingCharacters(in: .whitespacesAndNewlines),
                  (rawExecutablePath as NSString).lastPathComponent == "perplexity",
                  let details = processArgumentsProvider(process.pid),
                  CmuxTaskManagerCodingAgentDefinition.matchingDefinition(
                      processName: process.name,
                      processPath: rawExecutablePath,
                      arguments: details.arguments,
                      environment: details.environment
                  )?.id == "perplexity",
                  interactiveStdioProbe(process.pid),
                  let resolved = resolver.resolve(
                      pid: process.pid,
                      arguments: details.arguments,
                      environment: details.environment,
                      expectedSurfaceID: surfaceID,
                      homeDirectory: homeDirectory,
                      fileManager: fileManager
                  ),
                  let sanitizedArguments = AgentLaunchSanitizer.sanitizedLaunchArguments(
                      details.arguments,
                      launcher: "",
                      fallbackKind: "perplexity"
                  ) else {
                continue
            }

            let executablePath = PerplexitySessionResolver.stableExecutablePath(
                for: rawExecutablePath,
                fileManager: fileManager
            )
            var launchTail = Array(sanitizedArguments.dropFirst())
            if resolved.environment != "prod",
               !PerplexitySessionResolver.hasExplicitEnvironmentOption(in: sanitizedArguments) {
                launchTail.append(contentsOf: ["--environment", resolved.environment])
            }
            let key = PanelKey(workspaceId: workspaceID, panelId: surfaceID)
            let launchCommand = AgentLaunchCommandSnapshot(
                processDetectedLauncher: "perplexity",
                executablePath: executablePath,
                arguments: [executablePath] + launchTail,
                workingDirectory: resolved.cwd,
                environment: details.environment
            )
            results[key] = (
                snapshot: SessionRestorableAgentSnapshot(
                    kind: .perplexity,
                    sessionId: resolved.sessionId,
                    workingDirectory: resolved.cwd,
                    launchCommand: launchCommand,
                    registration: nil
                ),
                updatedAt: capturedAt,
                processIDs: scopedProcessIDsByPanelKey[key] ?? [process.pid],
                agentProcessIDs: [process.pid],
                sessionIDSource: .explicit
            )
        }
        return results
    }
}
