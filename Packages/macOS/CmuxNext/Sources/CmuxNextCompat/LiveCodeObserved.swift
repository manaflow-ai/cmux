// Live code for SwiftUI views (docs/cmux-next/live-code.md, "SwiftUI views"). A live code patch
// repoints a view's `body`, but SwiftUI calls a body again only when something the view depends on
// changed, so a patched body would wait for the next unrelated change. A view that holds a
// ``LiveCodeObserved`` depends on ``LiveCodeTick``, which moves once per patch applied or undone
// (CmuxNextLiveCode's redraw): its body runs again with the new code, and its @State, focus and
// scroll position stay, as InjectionIII's `@ObserveInjection` does. scripts/measure/
// live-code-swiftui-probe.sh checks it against the other redraws (a new identity loses @State).
//
// Only a Debug, bench or live code build watches for patches. In any other build the property holds
// nothing and nothing moves the tick.
public import Combine
public import SwiftUI

/// Moves once per live code patch applied or undone. Read on the main thread.
public final class LiveCodeTick: ObservableObject, @unchecked Sendable {
    public static let shared = LiveCodeTick()
    @Published public private(set) var generation = 0

    @MainActor
    public func advance() {
        generation += 1
    }
}

/// Put one in every SwiftUI view, as `let liveCode = LiveCodeObserved()`: after a live code patch
/// the view's body runs again, its state kept. A `let` with a value stays out of the view's
/// memberwise initializer.
public struct LiveCodeObserved: DynamicProperty {
    #if DEBUG || CMUX_BENCH_HOOKS || CMUX_LIVE_CODE
    @ObservedObject private var tick: LiveCodeTick
    #endif

    /// Main actor, as ObservedObject is: a view builds it from its own (main actor) initializer.
    @MainActor
    public init() {
        #if DEBUG || CMUX_BENCH_HOOKS || CMUX_LIVE_CODE
        _tick = ObservedObject(wrappedValue: LiveCodeTick.shared)
        #endif
    }
}
