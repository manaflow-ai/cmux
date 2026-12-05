#if os(iOS) && DEBUG  // The performance tools exist only in DEBUG and Demo builds of the iPhone app.
import Foundation
import Testing
@testable import CmuxMobileShell

/// The stack a held main thread is reported with (`PerfStallSampler.line`). The monitor's stall
/// events said how long a frame took and how much of it was the Workspaces list's own work; on a
/// phone a 391 ms one was 5 ms of list work and the rest unnamed.
@Suite struct PerfStallSamplerTests {
    private typealias Frame = PerfStallSampler.Frame

    private func system(_ symbol: String, _ image: String = "UIKitCore") -> Frame { Frame(image: image, symbol: symbol, own: false) }
    private func own(_ symbol: String) -> Frame { Frame(image: "CmuxMobileApp.debug.dylib", symbol: symbol, own: true) }

    /// The sampler's own frames go, the innermost frames stay whatever image they are in, and
    /// past them only the app's own are kept.
    @Test func theLineIsWhatWasRunningThenWhoAskedForIt() {
        let frames = [own("closure #1 in static PerfStallSampler.start"), system("_sigtramp", "libsystem_platform.dylib"),
                      system("swift_retain", "libswiftCore.dylib"), system("Array.append", "libswiftCore.dylib"),
                      own("WorkspaceInbox.patch(_:)"), system("-[UICollectionView reloadData]"),
                      system("CA::Transaction::commit()", "QuartzCore"), own("WorkspacesListController.apply(_:)"),
                      system("UIApplicationMain"), own("main")]
        #expect(PerfStallSampler.line(frames) == "swift_retain (libswiftCore.dylib) ← Array.append (libswiftCore.dylib) ← "
            + "WorkspaceInbox.patch(_:) ← -[UICollectionView reloadData] (UIKitCore) ← WorkspacesListController.apply(_:) ← main")
    }

    /// A deep stack of the app's own frames is cut, innermost kept.
    @Test func aDeepStackKeepsItsInnermostOwnFrames() {
        let frames = (0..<40).map { own("f\($0)") }
        let kept = PerfStallSampler.line(frames).components(separatedBy: " ← ")
        #expect(kept.first == "f0")
        #expect(kept.count == max(PerfStallSampler.leafFrames, PerfStallSampler.appFrames))
    }

    @Test func noFramesIsSaid() {
        #expect(PerfStallSampler.line([]) == "no stack")
        #expect(PerfStallSampler.line([system("_sigtramp", "libsystem_platform.dylib")]) == "no stack")
    }

    @Test func aNameIsCutToAReadableLength() {
        #expect(PerfStallSampler.short("protocol witness for Foo.bar() in conformance Baz") == "Foo.bar() in conformance Baz")
        #expect(PerfStallSampler.short(String(repeating: "x", count: 400)).count == 140)
        #expect(PerfStallSampler.demangle("$s4main3fooyyF") == "main.foo() -> ()")
        #expect(PerfStallSampler.demangle("objc_msgSend") == "objc_msgSend")
    }
}
#endif
