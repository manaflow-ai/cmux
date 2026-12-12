#if os(iOS) && DEBUG
import Testing
@testable import CmuxMobileChief

/// The bench's software-drawing number: the samples of the stacks that pass through one function.
@Suite struct ChiefBenchSoftwareDrawTests {
    @Test func theTimeUnderAFunctionIsItsStacksSamples() {
        let folded = """
        main (App);CA::Transaction::commit() (QuartzCore);SwiftUI.CGDrawingLayer.draw(in:) (SwiftUICore);argb32_image (CoreGraphics) 30
        main (App);CA::Transaction::commit() (QuartzCore);SwiftUI.CGDrawingLayer.draw(in:) (SwiftUICore) 5
        main (App);UICollectionView layoutSubviews (UIKitCore) 100
        """
        // 35 samples, 2 ms apart.
        #expect(ChiefBenchStackSampler.milliseconds(in: folded, under: "CGDrawingLayer") == 70)
        #expect(ChiefBenchStackSampler.milliseconds(in: folded, under: "RBLayer") == 0)
        #expect(ChiefBenchStackSampler.milliseconds(in: "", under: "CGDrawingLayer") == 0)
    }
}
#endif
