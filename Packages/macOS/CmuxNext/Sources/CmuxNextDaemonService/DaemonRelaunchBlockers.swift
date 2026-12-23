import CoreGraphics
public import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxUpdater

/// Computes the safe-to-relaunch snapshot for an app update beside ``DaemonService`` so the
/// large CmuxNextApp target does not grow for updater work.
public extension DaemonService {
    /// Reads the daemon's confirmed tab mirror and the acpmux/status overlays.
    /// A relaunch waits for active agent turns and foreground work, while a short hardware-input
    /// quiet window (`quietInput`, nil for ``UpdateRelaunchBlockers/quietInputPeriod``) protects a
    /// focused typing session.
    @MainActor
    func currentRelaunchBlockers(quietInput: Duration? = nil, tabActivity: @MainActor (TabModel) -> RelaunchTabActivity) -> UpdateRelaunchBlockers {
        let quietInput = quietInput ?? UpdateRelaunchBlockers.quietInputPeriod
        guard store.isLoaded,
              case .connected = store.connectionState,
              connection != nil else {
            return .daemonUnavailable
        }
        let tabs = store.workspaces.flatMap { workspace in
            workspace.screens.flatMap { screen in
                screen.panes.flatMap(\.tabs)
            }
        }
        var busyAgents = Set<String>()
        var runningCommands = Set<String>()
        for tab in tabs {
            let activity = tabActivity(tab)
            if activity.busyAgent { busyAgents.insert(tab.id) }
            if activity.runningCommand { runningCommands.insert(tab.id) }
        }
        let quietSeconds = Double(quietInput.components.seconds) + Double(quietInput.components.attoseconds) / 1e18
        let userInputActive = Self.secondsSinceInput() < quietSeconds
        return UpdateRelaunchBlockers(busyAgentCount: busyAgents.count,
                                      runningCommandCount: runningCommands.count,
                                      userInputActive: userInputActive)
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
