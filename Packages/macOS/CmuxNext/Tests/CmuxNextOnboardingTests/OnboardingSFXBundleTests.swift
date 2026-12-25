@testable import CmuxNextOnboarding
import Foundation
import Testing

@Suite struct OnboardingSFXBundleTests {
    @Test func bundledM4ASamplesDecodeWithExactFrameCountsAndSignal() throws {
        let bank = OnboardingSoundEngine.loadBundledSFXSamples()

        let expectedKeystrokeFrames = [4_224, 4_223, 4_224, 4_224, 4_224, 4_224, 4_224, 4_223]
        #expect(bank.keystrokes.count == expectedKeystrokeFrames.count)
        for (idx, sample) in bank.keystrokes.enumerated() {
            #expect(sample.samples.count == expectedKeystrokeFrames[idx], "keystroke-0\(idx + 1) frame count")
            #expect(sample.rateScale == 1.0, "keystroke-0\(idx + 1) expected 48 kHz")
            let peak = sample.samples.reduce(Float(0)) { max($0, abs($1)) }
            #expect(peak > 0.1, "keystroke-0\(idx + 1) decoded silent")
        }

        let returnKey = try #require(bank.returnKey)
        #expect(returnKey.samples.count == 7_584)
        #expect(returnKey.rateScale == 1.0)
        #expect(returnKey.samples.reduce(Float(0)) { max($0, abs($1)) } > 0.1)

        let mouseClick = try #require(bank.mouseClick)
        #expect(mouseClick.samples.count == 7_920)
        #expect(mouseClick.rateScale == 1.0)
        #expect(mouseClick.samples.reduce(Float(0)) { max($0, abs($1)) } > 0.1)

        let textBreak = try #require(bank.textBreak)
        #expect(textBreak.left.count == 45_696)
        #expect(textBreak.right.count == 45_696)
        #expect(textBreak.rateScale == 1.0)
        #expect(textBreak.left.reduce(Float(0)) { max($0, abs($1)) } > 0.1)
        #expect(textBreak.right.reduce(Float(0)) { max($0, abs($1)) } > 0.1)
    }
}
