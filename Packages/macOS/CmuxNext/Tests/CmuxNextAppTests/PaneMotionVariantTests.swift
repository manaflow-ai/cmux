import AppKit
@testable import CmuxNextLayout
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// The Debug choice `motion.pane.variant` and the spring tokens it names: a split, a close, a zoom and an unzoom take
/// their spring from it (`PaneCommitMotion.Act.spring(_:)`).
@MainActor
@Suite
struct PaneMotionVariantTests {
    /// The standard variant names the tokens of the motion pairs, so what `MotionCapTests` proves for a
    /// pair (its exit ends sooner than its enter, at every speed) holds for the variant's springs.
    @Test func theStandardVariantRunsTheTokensOfTheMotionPairs() {
        let standard = PaneMotionVariant.standard
        #expect(MotionPair.pane.enter == .spring(standard.splitSpring), "a split does not name the enter of the pane pair")
        #expect(standard.closeSpring.map { MotionPair.pane.exit == .spring($0) } == true, "a close does not name the exit of the pane pair")
        #expect(MotionPair.zoom.enter == .spring(standard.expandSpring), "a zoom does not name the enter of the zoom pair")
        #expect(MotionPair.zoom.exit == .spring(standard.restoreSpring), "an unzoom does not name the exit of the zoom pair")
    }

    /// The acts take the chosen variant's springs: the standard one keeps the shipping motion, each close variant
    /// changes the close only (crisp changes every act), and snap shows a close in one frame.
    @Test func eachActTakesTheChosenVariantsSpring() {
        typealias Act = PaneCommitMotion.Act
        #expect(Act.split.spring(.standard) == .split)
        #expect(Act.close.spring(.standard) == .paneClose)
        #expect(Act.zoom.spring(.standard) == .zoom)
        #expect(Act.unzoom.spring(.standard) == .unzoom)
        #expect(Act.close.spring(.matched) == Act.split.spring(.matched), "a matched close does not take the split's time")
        #expect(Act.close.spring(.crisp) == .disappear)
        #expect(Act.close.spring(.snap) == nil, "a snap close moves")
        for variant in [PaneMotionVariant.matched, .snap] {
            #expect(Act.split.spring(variant) == .split && Act.zoom.spring(variant) == .zoom && Act.unzoom.spring(variant) == .unzoom,
                    "\(variant) changes more than the close")
        }
    }

    @Test func debugChoiceIsInertUntilItsStoreIsActivatedAndResetsToCurrent() {
        let store = TunableStore()
        let choice = LayoutTunables.paneMotionVariant
        store.register(LayoutTunables.all)
        store.set(choice.key, PaneMotionVariant.snap.tunableValue)
        #expect(choice.value(in: store) == .standard)
        store.activate(file: nil)
        #expect(choice.value(in: store) == .snap)
        store.reset([choice.key])
        #expect(choice.value(in: store) == .standard)
    }
}
