import Foundation; public import CmuxNextBrowserCore
public import Observation

/// Observable owner of a ``BrowserTabStateMachine`` that suppresses no-op
/// Observation notifications and decouples high-frequency `.progress` ticks
/// from `state` observers.
///
/// Reading `state` tracks only non-progress transitions (`url`, `title`,
/// `phase`, `canGoBack`, `security`, etc.) while still returning the live
/// `progress` value from the underlying state machine. Reading `loadProgress`
/// tracks progress updates separately so observers that do not draw a loading
/// bar (the default) never wake on `OnLoadingProgressChange` ticks.
@MainActor
@Observable
public final class ObservableBrowserTabState {
    @ObservationIgnored private var machine: BrowserTabStateMachine
    private var observedState: BrowserTabState
    public private(set) var loadProgress: Double

    public init(state: BrowserTabState = BrowserTabState()) {
        machine = BrowserTabStateMachine(state: state)
        observedState = Self.withoutProgress(state)
        loadProgress = state.progress
    }

    public var state: BrowserTabState {
        var current = observedState
        current.progress = machine.state.progress
        return current
    }

    @discardableResult
    public func apply(_ event: BrowserNavigationEvent) -> Bool {
        guard machine.apply(event) else { return false }
        let next = machine.state
        if next.progress != loadProgress { loadProgress = next.progress }
        let nextObserved = Self.withoutProgress(next)
        if nextObserved != observedState { observedState = nextObserved }
        return true
    }

    private static func withoutProgress(_ state: BrowserTabState) -> BrowserTabState {
        var stripped = state
        stripped.progress = 0
        return stripped
    }
}
