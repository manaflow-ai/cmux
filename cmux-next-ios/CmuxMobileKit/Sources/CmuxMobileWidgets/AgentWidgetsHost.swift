import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// What the app gives the Widgets screens: the agent that writes scripts, the live data, and
/// a way to redraw the Home Screen widgets. The shell configures it at launch
/// (CmuxMobileShell `AgentWidgetsBridge`); the Settings page reads it.
@MainActor
public final class AgentWidgetsHost {
    public static let shared = AgentWidgetsHost()

    public var store: WidgetStore = .shared
    /// The agent that writes widgets; nil when none is reachable (no Mac paired, signed out).
    public var author: (any WidgetAuthor)?
    /// Why `author` is nil, in the person's words.
    public var authorUnavailableReason: String = String(localized: "Pair a Mac with cmux so an agent can build widgets.", bundle: .module)
    /// The current data, as the widgets will see it.
    public var snapshot: @MainActor () -> CmuxWidgetSnapshot = { WidgetStore.shared.snapshot() }
    /// Answers pending `cmux.ask` prompts now (the shell sets it).
    public var answerPendingAsks: @MainActor () -> Void = {}

    public init() {}

    /// `-cmux-mobile-widgets-reset` ran this launch (DEBUG).
    var didReset = false

    public func reloadWidgets() {
        #if canImport(WidgetKit) && os(iOS)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    public func save(_ spec: AgentWidgetSpec) {
        store.save(spec)
        reloadWidgets()
    }

    public func delete(id: String) {
        store.delete(id: id)
        reloadWidgets()
    }
}
