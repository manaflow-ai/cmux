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

    /// A UI test turns accessibility on, and the app then broadcasts every change to the runner:
    /// that framework's time is the harness's, only while the harness's library is loaded.
    /// Without a UI test, accessibility on is an assistive technology and its time is the app's.
    @Test func accessibilityCountsAsTheHarnessOnlyUnderAUITest() {
        let loaded: [String: Range<UInt>] = ["XCTAutomationSupport": 100..<200, "UIAccessibility": 500..<600, "UIKitCore": 900..<1000]
        #expect(ChiefBenchStackSampler.harnessRanges { loaded[$0] } == [100..<200, 500..<600])
        let noTest: [String: Range<UInt>] = ["UIAccessibility": 500..<600, "UIKitCore": 900..<1000]
        #expect(ChiefBenchStackSampler.harnessRanges { noTest[$0] }.isEmpty)
    }

    @Test func aStackWithTheHarnessOnItCountsAsItsTime() {
        let ranges: [Range<UInt>] = [100..<200, 500..<600]
        func isHarness(_ frames: [UInt]) -> Bool {
            frames.withUnsafeBufferPointer { ChiefBenchStackSampler.isHarness($0, in: ranges) }
        }
        #expect(isHarness([950, 150, 910]))
        #expect(isHarness([950, 599]))
        #expect(!isHarness([950, 600, 99, 200]))
        #expect(!isHarness([]))
    }

    /// A traced frame says where its time went: its longest sections, longest first.
    @Test func aTracedFramesSectionsAreItsLongestInMilliseconds() {
        let line = ChiefBenchRecorder.traceSections([
            "transcript bat": 0.0042, "store saveTranscript": 0.0031, "transcript dif": 0.0001,
        ])
        #expect(line == #"{"transcript bat":4.2,"store saveTranscript":3.1}"#)
        #expect(ChiefBenchRecorder.traceSections([:]) == "{}")
        let many = Dictionary(uniqueKeysWithValues: (1...9).map { ("s\($0)", Double($0) / 1000) })
        #expect(ChiefBenchRecorder.traceSections(many).hasPrefix(#"{"s9":9.0,"s8":8.0,"#))
        #expect(ChiefBenchRecorder.traceSections(many).split(separator: ",").count == 6)
    }
}
#endif
