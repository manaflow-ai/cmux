#if os(iOS) && DEBUG  // The performance tools exist only in DEBUG and Demo builds of the iPhone app.
import Foundation
import Testing
@testable import CmuxMobileShell

/// The stack a held main thread is reported with (`PerfStallSampler.line`). The monitor's stall
/// events said how long a frame took and how much of it was the Workspaces list's own work; on a
/// phone a 391 ms one was 5 ms of list work and the rest unnamed.
@Suite struct PerfStallSamplerTests {
    private typealias Frame = PerfStallSampler.Frame

    private func system(_ symbol: String, _ image: String = "UIKitCore", at offset: UInt = 0x10, past: UInt = 8) -> Frame {
        Frame(image: image, symbol: symbol, own: false, offset: offset, past: past)
    }
    private func own(_ symbol: String) -> Frame { Frame(image: "CmuxMobileApp.debug.dylib", symbol: symbol, own: true) }

    /// The sampler's own frames go, the innermost frames stay whatever image they are in, and
    /// past them only the app's own are kept.
    @Test func theLineIsWhatWasRunningThenWhoAskedForIt() {
        let frames = [own("closure #1 in static PerfStallSampler.start"), system("_sigtramp", "libsystem_platform.dylib"),
                      system("swift_retain", "libswiftCore.dylib"), system("Array.append", "libswiftCore.dylib"),
                      own("WorkspaceInbox.patch(_:)"), system("-[UICollectionView reloadData]"),
                      system("CA::Transaction::commit()", "QuartzCore"), own("WorkspacesListController.apply(_:)"),
                      system("UIApplicationMain"), own("main")]
        #expect(PerfStallSampler.line(frames) == "swift_retain (libswiftCore.dylib+0x10) ← Array.append (libswiftCore.dylib+0x10) ← "
            + "WorkspaceInbox.patch(_:) ← -[UICollectionView reloadData] (UIKitCore+0x10) ← CA::Transaction::commit() (QuartzCore+0x10) ← "
            + "WorkspacesListController.apply(_:) ← UIApplicationMain (UIKitCore+0x10) ← main")
    }

    /// On a phone the signal trampoline has no name, and most of a system library's functions are
    /// not exported: the frame is its library and its place in it, which a Mac's copy of the phone's
    /// symbols names. The nearest exported name is kept only where it is the function's own (the
    /// first stacks from a phone named `_UIBarsUseNewPadHeights` for every UIKit frame, 2026-12-04).
    @Test func aSystemFrameWithNoNameOfItsOwnIsItsPlaceInItsLibrary() {
        let frames = [own("closure #2 in PerfStallSampler.start"), system("<redacted>", "libsystem_platform.dylib"),
                      system("<redacted>", at: 0x1a2b3c), system("_UIBarsUseNewPadHeights", at: 0x9f00, past: 700_000),
                      system("objc_msgSend", "libobjc.A.dylib", at: 0x40, past: 0x20), own("main")]
        #expect(PerfStallSampler.line(frames) == "UIKitCore+0x1a2b3c ← UIKitCore+0x9f00 ← objc_msgSend (libobjc.A.dylib+0x40) ← main")
    }

    /// A deep stack of the app's own frames is cut, innermost kept.
    @Test func aDeepStackKeepsItsInnermostOwnFrames() {
        let frames = (0..<40).map { own("f\($0)") }
        let kept = PerfStallSampler.line(frames).components(separatedBy: " ← ")
        #expect(kept.first == "f0")
        #expect(kept.count == max(PerfStallSampler.leafFrames, PerfStallSampler.appFrames))
        #expect(kept.last == "f\(max(PerfStallSampler.leafFrames, PerfStallSampler.appFrames) - 1)")
    }

    @Test func noFramesIsSaid() {
        #expect(PerfStallSampler.line([]) == "no stack")
        #expect(PerfStallSampler.line([system("_sigtramp", "libsystem_platform.dylib")]) == "no stack")
    }

    /// A hold longer than the buffer keeps every other stack it has (and is sampled half as often
    /// from there), so its stacks are of all of it.
    @Test func aFullBufferKeepsEveryOtherStack() {
        #expect(PerfStallSampler.thinned(Array(0..<8)) == [0, 2, 4, 6])
        #expect(PerfStallSampler.thinned(Array(0..<7)) == [0, 2, 4, 6])
        #expect(PerfStallSampler.thinned(PerfStallSampler.thinned(Array(0..<64))).count == 16)
        #expect(PerfStallSampler.thinned([Int]()) == [])
    }

    @Test func aNameIsCutToAReadableLength() {
        #expect(PerfStallSampler.short("protocol witness for Foo.bar() in conformance Baz") == "Foo.bar() in conformance Baz")
        #expect(PerfStallSampler.short(String(repeating: "x", count: 400)).count == 140)
        // An optimized build's copies of a function are the function.
        #expect(PerfStallSampler.short("function signature specialization <Arg[1] = Dead> of static Foo.bar(ms: Swift.Double) -> ()")
            == "static Foo.bar(ms: Swift.Double) -> ()")
        #expect(PerfStallSampler.short("function signature specialization <Arg[0] = Owned To Guaranteed> of generic specialization <Swift.Array<Swift.Int>> of Foo.baz<A>(A) -> ()")
            == "Foo.baz<A>(A) -> ()")
        #expect(PerfStallSampler.short("generic specialization Foo.bar()") == "Foo.bar()")
        #expect(PerfStallSampler.demangle("$s4main3fooyyF") == "main.foo() -> ()")
        #expect(PerfStallSampler.demangle("objc_msgSend") == "objc_msgSend")
    }
}
#endif
