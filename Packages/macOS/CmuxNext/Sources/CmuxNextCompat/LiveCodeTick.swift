// Live code for SwiftUI views (docs/cmux-next/live-code.md, "SwiftUI views"). A live code patch
// repoints a view's `body`, but SwiftUI calls a body again only when something the view depends on
// changed, so a patched body would wait for the next unrelated change. A view whose body starts with
// `let _ = LiveCodeTick.observe()` depends on ``LiveCodeTick``, which moves once per patch applied or
// undone (CmuxNextLiveCode's redraw): its body runs again with the new code, and its @State, focus and
// scroll position stay, as InjectionIII's `@ObserveInjection` does. scripts/measure/
// live-code-swiftui-probe.sh checks it against the other redraws (a new identity loses @State).
//
// Observation, not SwiftUI: macOS UI is AppKit (plans/cmux-next/no-swiftui-DESIGN.md), so this file
// adds no SwiftUI import. Only a live code build (Info.plist CMUXLiveCodeBuild, what a tagged DEV build
// is by default) reads the tick; in any other build, a plain Debug build included, observe() does
// nothing, so a view depends on nothing new.
public import Foundation
public import Observation

/// Moves once per live code patch applied or undone. Main actor, as the views that read it are.
@MainActor
@Observable
public final class LiveCodeTick {
    public static let shared = LiveCodeTick()
    public private(set) var generation = 0

    private init() {}

    /// A live code build: read once, from the app's Info.plist.
    public nonisolated static let isLiveCodeBuild =
        Bundle.main.object(forInfoDictionaryKey: "CMUXLiveCodeBuild") as? Bool == true

    public func advance() {
        generation += 1
    }

    /// Call first in every SwiftUI view body, as `let _ = LiveCodeTick.observe()`: after a live code
    /// patch the body runs again, its state kept.
    @inline(__always)
    public static func observe() {
        #if DEBUG || CMUX_BENCH_HOOKS || CMUX_LIVE_CODE
        if isLiveCodeBuild { _ = shared.generation }
        #endif
    }
}
