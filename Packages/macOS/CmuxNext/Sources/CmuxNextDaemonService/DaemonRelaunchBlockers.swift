import CoreGraphics
import CmuxNextBridge
public import CmuxUpdater

/// Computes the safe-to-relaunch snapshot for an app update beside ``DaemonService`` so the
/// large CmuxNextApp target does not grow for updater work.
public extension DaemonService {
    /// Reads the daemon's confirmed tab mirror and the acpmux/status overlays.
    /// A relaunch waits for active agent turns and foreground work, while a short hardware-input
    /// quiet window (`quietInput`, nil for ``UpdateRelaunchBlockers/quietInputPeriod``) protects a
    /// focused typing session.
    @MainActor
    func currentRelaunchBlockers(quietInput: Duration? = nil) -> UpdateRelaunchBlockers {
        let quietInput = quietInput ?? UpdateRelaunchBlockers.quietInputPeriod
        guard relaunchMirrorAvailable else { return .daemonUnavailable }
        // Walks the mirror in place: the updater asks once a second while an install waits, and
        // flattening every workspace's tabs into one array first copied them all each time
        // (Sentry CMUXTERM-MACOS-52M8, a 2 s main-thread hang in this walk).
        var busyAgents = Set<String>()
        var runningCommands = Set<String>()
        for workspace in store.workspaces {
            for screen in workspace.screens {
                for pane in screen.panes {
                    for tab in pane.tabs {
                        for report in StatusMapping.shared.reports(tab) {
                            switch report.source {
                            case .agent where report.state.isWorking:
                                busyAgents.insert(tab.id)
                            case .command, .run, .program, .terminalProgress:
                                guard report.state.isLoading || report.state.isWorking else { continue }
                                runningCommands.insert(tab.id)
                            default:
                                break
                            }
                        }
                    }
                }
            }
        }
        let quietSeconds = Double(quietInput.components.seconds) + Double(quietInput.components.attoseconds) / 1e18
        let userInputActive = Self.secondsSinceInput() < quietSeconds
        return UpdateRelaunchBlockers(busyAgentCount: busyAgents.count,
                                      runningCommandCount: runningCommands.count,
                                      userInputActive: userInputActive)
    }

    /// Whether the daemon's tab mirror can be trusted for a relaunch decision (loaded, connected),
    /// without walking it. ``currentRelaunchBlockers(quietInput:)`` answers ``UpdateRelaunchBlockers/daemonUnavailable``
    /// when this is false; Update When Idle needs only this, not the per-tab counts.
    @MainActor
    var relaunchMirrorAvailable: Bool {
        guard store.isLoaded, case .connected = store.connectionState else { return false }
        return connection != nil
    }

    /// Seconds since the last keyboard, pointer or scroll input anywhere in this login session.
    nonisolated static func secondsSinceInput() -> Double {
        let inputTimes = [
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .scrollWheel),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseDown),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .otherMouseDown),
        ]
        return inputTimes.min() ?? .infinity
    }
}
