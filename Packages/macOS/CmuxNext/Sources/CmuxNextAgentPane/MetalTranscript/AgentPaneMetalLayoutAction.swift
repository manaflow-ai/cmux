#if DEBUG || CMUX_BENCH_HOOKS
public import CmuxNextActions
import CmuxNextDesign

/// Switch Metal Transcript Layout (`cmux debug metal-transcript-layout`, the palette): flips every agent chat pane
/// between Metal only and side by side (``AgentPaneMetalLayout``) while the Metal transcript is on, live, and keeps the
/// pick in Debug Settings' store, so the next launch opens in it. `layout` sets one instead: `metal-only`,
/// `side-by-side`, or `build` (the build's own: Metal only in the `metal-transcript` build).
///
/// The prototype is DEBUG only, so is the action: its descriptor joins the registry where it binds, as an ad hoc row
/// would, and no release catalog carries it.
@MainActor
public struct AgentPaneMetalLayoutAction {
    public static let id = ActionID(rawValue: "debug.metalTranscriptLayout")
    static let argument = "layout"
    /// The picks it changes: the ones the panes read.
    let picks: AgentPaneMetalPicks

    init(picks: AgentPaneMetalPicks) { self.picks = picks }
    public init() { self.init(picks: AgentPaneMetalPicks()) }

    static var descriptor: ActionDescriptor {
        ActionDescriptor(
            id: id, title: "Switch Metal Transcript Layout",
            description: "Agent chats show the Metal transcript alone at full width, or beside React's page.",
            keywords: ["metal", "transcript", "layout", "solo", "only", "side by side", "split", "react", "debug"],
            category: .agents, symbol: "rectangle.split.2x1", surfaces: [.palette],
            arguments: [ActionArgument(name: argument, title: "Layout", kind: .enumeration(AgentPaneMetalLayout.allCases.map {
                ActionEnumCase(value: $0.rawValue, title: $0.tunableTitle)
            }), isRequired: false)],
            cliName: "debug metal-transcript-layout",
            surfacePlan: ActionSurfacePlan(palette: .offered, cli: .offered, contextMenuExemption: .noObject))
    }

    /// Adds the action to `registry` and binds it.
    public func bind(into registry: ActionRegistry) {
        if registry.descriptor(for: Self.id) == nil { registry.seed([Self.descriptor]) }
        registry.bindEffect(Self.id) { invocation in
            guard let raw = invocation[Self.argument]?.stringValue else {
                select(picks.layout == .metalOnly ? .sideBySide : .metalOnly)
                return .done
            }
            guard let picked = AgentPaneMetalLayout(rawValue: raw) else {
                return .refused("Choose one of: " + AgentPaneMetalLayout.allCases.map(\.rawValue).joined(separator: ", "))
            }
            select(picked)
            return .done
        }
    }

    /// Keeps `layout` (the default removes the pick); every live pane follows the store.
    func select(_ layout: AgentPaneMetalLayout) {
        let tunable = AgentPaneMetalLayout.tunable, store = picks.store
        if layout == tunable.defaultValue { store.reset([tunable.key]) } else { store.set(tunable.key, layout.tunableValue) }
    }
}
#endif
