import CmuxNextCompat
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// Whether agent chat panes open with the Metal transcript beside the React page at launch (``AgentPaneMetalSide``).
///
/// `CMUX_METAL_TRANSCRIPT=1` turns it on and `CMUX_METAL_TRANSCRIPT=0` off in any DEBUG or bench build. Unset, it is on
/// in the prototype's own DEBUG build, the one tagged `metal-transcript` (`com.cmuxterm.app.debug.metal.transcript`),
/// so that build shows the split as it opens, with no relaunch through `open --env` (Aziz: "enable the switch
/// automatically"); off everywhere else. Read once at launch; `debug.metal_transcript` `live` still flips the panes on
/// screen.
nonisolated enum AgentPaneMetalSwitch {
    static let environmentKey = "CMUX_METAL_TRANSCRIPT"
    /// The tag of the build the split is on in by default (``BuildIdentity/devTag``).
    static let prototypeTag = "metal-transcript"

    /// This launch's switch: the process's environment and the app's own bundle (its id and the tag it ships, never an
    /// inherited `CMUX_TAG`).
    static let atLaunch = isOn(environment: ProcessInfo.processInfo.environment, bundle: .main)

    /// The switch for a launch of `bundle` with `environment`; `debug`: a DEBUG compile (a bench build keeps it off
    /// unless asked).
    static func isOn(environment: [String: String], bundle: Bundle, debug: Bool = isDebugCompile) -> Bool {
        switch environment[environmentKey] {
        case "1": true
        case "0": false
        default: debug && BuildIdentity(bundle: bundle).devTag == prototypeTag
        }
    }

    #if DEBUG
    static let isDebugCompile = true
    #else
    static let isDebugCompile = false
    #endif
}
#endif
