#if os(iOS) && DEBUG
import Foundation
import Testing
@testable import CmuxMobileChief

/// The bench takes the UI test harness's own main-thread time out of a frame
/// (`ChiefBenchStackSampler.takeHarnessShare()`). It knows the harness by the
/// address range of its library's code in this process.
/// On the main actor: the sampler is made there (it samples the thread that makes it).
@Suite @MainActor struct ChiefBenchHarnessTimeTests {
    @Test func aLoadedImagesCodeHasARange() throws {
        // The process's own executable is always loaded.
        let name = try #require(Bundle.main.executableURL?.lastPathComponent)
        let range = try #require(ChiefBenchStackSampler.codeRange(ofImageNamed: name))
        #expect(!range.isEmpty)
    }

    @Test func anImageThatIsNotLoadedHasNone() {
        #expect(ChiefBenchStackSampler.codeRange(ofImageNamed: "NoSuchImage-\(UUID().uuidString)") == nil)
    }

    @Test func nothingSampledIsNoHarnessTime() {
        // No phase records: the recorder takes nothing out of a frame.
        #expect(ChiefBenchStackSampler().takeHarnessShare() == 0)
    }
}
#endif
