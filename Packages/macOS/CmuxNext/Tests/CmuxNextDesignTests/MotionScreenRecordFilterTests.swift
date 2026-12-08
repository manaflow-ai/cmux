#if DEBUG || CMUX_BENCH_HOOKS
@testable import CmuxNextDesign
import Testing

/// `debug.motion record_start`'s `filter` word (frame-rules lane, 2026-12-07): a film of a path that opens a window
/// (a second window, a hover card, a menu) asks for `app`, the one filter whose film holds a window made after the
/// start, and tells from the reply's `filter` whether the build knows it. A build without `app` answered `window`
/// to any word but `display`; that answer must stay what an unknown word gets, so the caller can still tell.
nonisolated struct MotionScreenRecordFilterTests {
    typealias Filter = ScreenRecording.Filter

    @Test func noWordIsTheDisplayFilter() {
        #expect(Filter(asked: nil, hasDisplay: true) == .display)
        #expect(Filter(asked: "display", hasDisplay: true) == .display)
    }

    @Test func appIsAFilterOfItsOwn() {
        #expect(Filter(asked: "app", hasDisplay: true) == .app)
        #expect(Filter.app.rawValue == "app")
    }

    @Test func anUnknownWordIsTheWindowFilter() {
        #expect(Filter(asked: "window", hasDisplay: true) == .window)
        #expect(Filter(asked: "application", hasDisplay: true) == .window)
    }

    @Test func aScreenFilterNeedsTheWindowsScreen() {
        for asked in [nil, "display", "app", "window"] {
            #expect(Filter(asked: asked, hasDisplay: false) == .window, "asked \(asked ?? "nothing")")
        }
    }
}
#endif
