import CmuxNextCompat
import CmuxNextDesign
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// How an agent chat pane shows the Metal transcript while its switch is on (``AgentPaneMetalSwitch``): Metal alone in
/// the transcript's place, or beside React's page (Aziz, dogfooding the `metal-transcript` build: "is there a way for me
/// to only focus on metal"). The person's pick lives in Debug Settings' store (``tunable``, `debug-tunables.json`), so it
/// lasts across launches; `build`, the default, is Metal only in the prototype's own DEBUG build and side by side
/// anywhere else. The switch still decides whether Metal shows at all.
nonisolated enum AgentPaneMetalLayout: String, Sendable, CaseIterable, TunableChoice {
    /// The build's own layout: Metal only in the build tagged `metal-transcript`, side by side elsewhere.
    case build
    /// Metal draws the transcript at the pane's full width, over React's, whose page stays alive underneath for its
    /// composer, its asks and the records the Metal side reads (``AgentPaneMetalSolo``).
    case metalOnly = "metal-only"
    /// React's page, composer included, on the left half and Metal on the right (``AgentPaneMetalSide``).
    case sideBySide = "side-by-side"

    var tunableTitle: String {
        switch self {
        case .build: "Follow the build (Metal only in metal-transcript)"
        case .metalOnly: "Metal only"
        case .sideBySide: "Side by side"
        }
    }

    /// The pick (Panes and Columns in Debug Settings; the Switch Metal Transcript Layout action sets it).
    static let tunable = Tunable<AgentPaneMetalLayout>.choice(
        "agentChat.metalTranscript.layout", .panes, "Metal transcript: layout",
        help: "While the Metal transcript is on (CMUX_METAL_TRANSCRIPT, or the metal-transcript build): Metal only draws the "
            + "transcript at the pane's full width above React's composer; Side by side keeps React's page on the left half. "
            + "Follow the build is Metal only in the metal-transcript build, side by side elsewhere.",
        default: .build, code: "AgentPaneMetalLayout.tunable")

    /// The layout `picked` comes to in a build that is (`prototype`) or is not the prototype's own.
    static func resolve(_ picked: AgentPaneMetalLayout, prototype: Bool) -> AgentPaneMetalLayout {
        guard picked == .build else { return picked }
        return prototype ? .metalOnly : .sideBySide
    }

    /// Whether `bundle` is the prototype's own DEBUG build (the one ``AgentPaneMetalSwitch`` turns on by itself).
    static func isPrototype(bundle: Bundle, debug: Bool = AgentPaneMetalSwitch.isDebugCompile) -> Bool {
        debug && BuildIdentity(bundle: bundle).devTag == AgentPaneMetalSwitch.prototypeTag
    }

    static let isPrototypeBuild = isPrototype(bundle: .main)
}

/// What a pane's Metal side reads its picks from (``AgentPaneMetalSide/picks``): Debug Settings' store and the build. Read
/// in a tracked scope, each follows its pick.
@MainActor
struct AgentPaneMetalPicks {
    var store = TunableStore.shared
    /// Whether this launch is the prototype's build.
    var prototype = AgentPaneMetalLayout.isPrototypeBuild

    /// The layout the pane shows now.
    var layout: AgentPaneMetalLayout { .resolve(AgentPaneMetalLayout.tunable.value(in: store), prototype: prototype) }
    /// Where its rows come from.
    var rows: AgentPaneMetalRowSource { AgentPaneMetalRowSource.tunable.value(in: store) }
}
#endif

nonisolated extension AgentPaneTunables {
    /// The Metal transcript prototype's tunables: registered in the builds that have the prototype.
    static var metalTranscript: [TunableDescriptor] {
        #if DEBUG || CMUX_BENCH_HOOKS
        [AgentPaneMetalLayout.tunable.descriptor, AgentPaneMetalRowSource.tunable.descriptor]
        #else
        []
        #endif
    }
}
