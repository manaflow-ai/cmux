import AppKit
@testable import CmuxNextFloating
import Testing

@MainActor @Suite struct ChiefMiniPlacementTests {
    @Test func aDragStartsAtThreePoints() {
        let origin = CGPoint(x: 100, y: 200)
        #expect(!ChiefPetPlacement.isDrag(from: origin, to: CGPoint(x: 102, y: 201)))
        #expect(ChiefPetPlacement.isDrag(from: origin, to: CGPoint(x: 103, y: 200)))
    }

    @Test func aSavedPositionIsKeptOnItsDisplay() {
        let visible = CGRect(x: -1280, y: 12, width: 1280, height: 720)
        let size = CGSize(width: 88, height: 80)
        #expect(ChiefPetPlacement.frame(saved: nil, size: size, in: visible).origin == CGPoint(x: -112, y: 36))
        #expect(ChiefPetPlacement.frame(saved: CGPoint(x: -200, y: 100), size: size, in: visible).origin == CGPoint(x: -200, y: 100))
        #expect(ChiefPetPlacement.frame(saved: CGPoint(x: 100, y: -50), size: size, in: visible).origin == CGPoint(x: -88, y: 12))
    }
}
