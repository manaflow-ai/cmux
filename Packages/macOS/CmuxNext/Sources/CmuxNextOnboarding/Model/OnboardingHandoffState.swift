public import Foundation
public import Observation

/// The level/restore state machine of a hand-off.
///
/// - `begin`: the stack steps aside (`.yield`: every stage window to `.normal`, Dock and menu bar back)
///   BEFORE the other app, alert or panel opens, so it opens in front.
/// - `stageTookKey`: the person came back (a click on onboarding, Cmd-Tab back with the card key,
///   the grant landing and the step bringing its window forward): `.restore`.
/// - `completed`: the awaited thing finished (the open panel closed, the authorization answered).
/// - `nothingTookOver`: past the bound cmux is still active with the stage key; nothing opened.
/// - `end`: the stage left, onboarding closed, or the card's I'm Done.
public nonisolated struct OnboardingHandoffState: Equatable, Sendable {
    public enum Effect: Equatable, Sendable { case none, yield, restore }

    public private(set) var reason: OnboardingHandoffReason?
    public private(set) var placement: OnboardingHandoffPlacement = .pending

    public init() {}

    public var isIdle: Bool { reason == nil }
    /// The stage's windows may float above other apps, the Dock and the menu bar only while idle.
    public var allowsFloating: Bool { isIdle }
    public var wait: OnboardingHandoffWait? { reason.map { OnboardingHandoffWait(reason: $0, placement: placement) } }

    public mutating func begin(_ reason: OnboardingHandoffReason) -> Effect {
        let wasIdle = isIdle
        self.reason = reason
        placement = .pending
        return wasIdle ? .yield : .none
    }

    public mutating func stageTookKey() -> Effect { end() }

    public mutating func completed(_ reason: OnboardingHandoffReason) -> Effect {
        self.reason == reason ? end() : .none
    }

    public mutating func nothingTookOver(appActive: Bool, stageKey: Bool) -> Effect {
        appActive && stageKey ? end() : .none
    }

    public mutating func placed(_ placement: OnboardingHandoffPlacement) {
        guard !isIdle else { return }
        self.placement = placement
    }

    public mutating func end() -> Effect {
        guard !isIdle else { return .none }
        reason = nil
        placement = .pending
        return .restore
    }
}

/// Shows the hand-off (immersive onboarding's controller); none for the plain onboarding window.
@MainActor
public protocol OnboardingHandoffPresenter: AnyObject {
    func handoffBegins(_ reason: OnboardingHandoffReason)
    func handoffCompleted(_ reason: OnboardingHandoffReason)
    func handoffReturn()
}

/// The one route every onboarding hand-off takes. `OnboardingModel` gives its steps services and
/// sources wrapped by it (`OnboardingHandoffServices`), so each call that opens another app, a panel
/// or a permission alert steps the stage aside first; a new stage that calls through its services
/// gets it for free.
@MainActor
@Observable
public final class OnboardingHandoffRouter {
    @ObservationIgnored public weak var presenter: (any OnboardingHandoffPresenter)?
    /// Every hand-off begun, in order (tests and `debug.onboarding`).
    @ObservationIgnored public private(set) var log: [OnboardingHandoffReason] = []
    /// Active `during(...)` call depth per reason so the presenter knows an awaited prompt,
    /// Keychain read, or open panel is still running and must not be timed out or buried.
    @ObservationIgnored private var awaitedCounts: [OnboardingHandoffReason: Int] = [:]
    /// What the stage shows while the person is away (the presenter sets it); nil when nobody is.
    public var wait: OnboardingHandoffWait?

    public init() {}

    /// True while any `during(...)` hand-off is still awaiting completion.
    public var isAwaiting: Bool { !awaitedCounts.isEmpty }

    /// True while a `during(...)` hand-off for `reason` is still awaiting completion.
    public func isAwaiting(_ reason: OnboardingHandoffReason) -> Bool { (awaitedCounts[reason] ?? 0) > 0 }

    /// The waiting card's I'm Done: the hand-off ends and the stage comes back.
    public func returnToStage() { presenter?.handoffReturn() }

    public func begin(_ reason: OnboardingHandoffReason) {
        log.append(reason)
        presenter?.handoffBegins(reason)
    }

    /// `work` with the stage aside for its whole run (an open panel, an authorization sheet, Keychain prompts).
    public func during<T>(_ reason: OnboardingHandoffReason, _ work: () async throws -> T) async rethrows -> T {
        awaitedCounts[reason, default: 0] += 1
        defer {
            let remaining = (awaitedCounts[reason] ?? 1) - 1
            if remaining > 0 {
                awaitedCounts[reason] = remaining
            } else {
                awaitedCounts.removeValue(forKey: reason)
                presenter?.handoffCompleted(reason)
            }
        }
        begin(reason)
        return try await work()
    }
}
