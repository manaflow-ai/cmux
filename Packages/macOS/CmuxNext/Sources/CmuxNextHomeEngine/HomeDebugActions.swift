public import CmuxNextActions
import CmuxNextDesign
import CmuxNextHome
public import Foundation

/// Home's Debug menu actions, one path for the menu and the palette (the App binds them once): Save Last
/// 10 Seconds (DEV and NIGHTLY: MessagesLab's flight recorder) and, in DEV builds, Agent Messages
/// Playground (``HomeAgentMessagePlayground``: the agent-message header variants live in the real Home
/// transcript, user 2026-11-02), and All Themes Playground (DEV and NIGHTLY, ``AllThemesPlaygroundWindow``:
/// every bundled theme as the App Theme, each element's contrast, user 2026-11-03).
@MainActor
public struct HomeDebugActions {
    private let flightRecorderOff: String
    private let themeFolders: [URL]
    private let homes: HomeChiefHomes?

    /// - Parameters:
    ///   - flightRecorderOff: The refusal when the flight recorder is off or no Home conversation is open.
    ///   - themeFolders: The bundled theme folders the All Themes playground reads.
    ///   - homes: The app's Chief Homes: the Agent Messages Playground's queued pill menu runs its Start now action.
    public init(flightRecorderOff: String, themeFolders: [URL] = [], homes: HomeChiefHomes? = nil) {
        self.flightRecorderOff = flightRecorderOff
        self.themeFolders = themeFolders
        self.homes = homes
    }

    /// Whether this process is a DEV or NIGHTLY build (covers both Debug compiles and tagged Azure dev bundles).
    private static var isDevOrNightlyBuild: Bool {
        if DevTools.isEnabled { return true }
        guard let bundle = Bundle.main.bundleIdentifier?.lowercased() else { return false }
        return bundle.contains(".debug") || bundle.contains(".dev") || bundle.contains(".nightly")
    }

    /// Binds `home.saveFlightRecording`, `debug.allThemesPlayground`, `home.chiefThinkingBurstLab` (DEV/NIGHTLY)
    /// and, in DEV builds, `home.agentMessagePlayground` (its `style`, `expanded`, `team`, `peer` and `dark`
    /// arguments switch the playground; none opens it as it is) and `home.chiefTeleportPlayground`.
    public func bind(into registry: ActionRegistry) {
        let off = flightRecorderOff
        // Both run on the input's turn and finish there (a dump written, a window shown): nothing to wait for.
        registry.bindEffect("home.saveFlightRecording", effect: { _ in
            HomeFlightRecording.saveLastSeconds() == nil ? .refused(off) : .done
        })
        registry.bindEffect("debug.allThemesPlayground", effect: { [playground = AllThemesPlaygroundWindow(folders: themeFolders)] _ in
            playground.show()
            return .done
        })
        if Self.isDevOrNightlyBuild {
            registry.seed([
                ActionDescriptor(
                    id: "home.chiefThinkingBurstLab",
                    title: "Chief Thinking & Burst Lab",
                    description: "Open the native Swift + macOS 26 Liquid Glass lab for Chief thinking states, tool traces, and instant iMessage burst texting.",
                    keywords: ["chief", "thinking", "burst", "tools", "glass", "liquid", "lab", "playground", "imessage", "debug"],
                    category: .window,
                    symbol: "square.stack.3d.up",
                    surfaces: [.palette],
                    cliName: "action home-chief-thinking-burst-lab",
                    isDebugOnly: false
                ),
            ])
            registry.bindEffect("home.chiefThinkingBurstLab", effect: { invocation in
                ChiefThinkingBurstLabWindow.show(
                    style: invocation["style"]?.intValue,
                    burstMode: invocation["burstMode"]?.intValue,
                    dark: invocation["dark"]?.boolValue
                )
                return .done
            })
        }
        #if DEBUG
        registry.bindEffect("home.agentMessagePlayground", effect: { [weak homes] invocation in
            HomeAgentMessagePlayground.show(style: invocation["style"]?.intValue, expanded: invocation["expanded"]?.boolValue,
                                            team: invocation["team"]?.boolValue, peer: invocation["peer"]?.stringValue,
                                            dark: invocation["dark"]?.boolValue,
                                            startsOwnAgents: { homes?.startsOwnAgents($0) })
            return .done
        })
        registry.bindEffect("home.mcpConnectPlayground", effect: { invocation in
            McpConnectCardPlayground.show(style: invocation["style"]?.intValue, fixture: invocation["fixture"]?.intValue,
                                          phase: invocation["phase"]?.intValue)
            return .done
        })
        // Debug > Before/After Table Playground: seven live ways to show a Before|After table.
        registry.bindEffect("home.compareTablePlayground", effect: { invocation in
            HomeComparePlayground().show(variant: invocation["variant"]?.intValue, row: invocation["row"]?.intValue,
                                         dark: invocation["dark"]?.boolValue)
            return .done
        })
        // Debug > Chief Teleport Playground: the location chip variants in every state, light and dark.
        registry.bindEffect("home.chiefTeleportPlayground", effect: { invocation in
            ChiefTeleportPlayground.show(state: invocation["state"]?.intValue)
            return .done
        })
        #endif
    }
}
