import CoreGraphics
@testable import CmuxNextBrowser
import QuartzCore
import Testing

@Suite struct CEFClipShapeZeroAllocTests {
    @Test func unclippedBoundsReturnsNilAndCuttingClipsProduceExpectedMask() throws {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        // A large surrounding clip whose corners do not touch bounds produces nil (no mask needed).
        let outer = CEFClipShape.RoundedRect(rect: CGRect(x: -50, y: -50, width: 500, height: 400), radius: 10)
        #expect(!CEFClipShape.cutsCorner(of: outer, into: bounds))
        #expect(!CEFClipShape.cutsSide(of: outer, into: bounds))
        #expect(CEFClipShape.path(bounds: bounds, clips: [outer]) == nil)

        // A corner-cutting clip produces a non-empty clipped path bounded by `bounds`.
        let rounded = CEFClipShape.RoundedRect(rect: bounds, radius: 12)
        #expect(CEFClipShape.cutsCorner(of: rounded, into: bounds))
        let clipped = try #require(CEFClipShape.path(bounds: bounds, clips: [rounded]))
        #expect(!CEFClipShape.showsNothing(clipped))
        #expect(clipped.boundingBoxOfPath == bounds)

        // A disjoint clip shows nothing.
        let disjoint = CEFClipShape.RoundedRect(rect: CGRect(x: 600, y: 0, width: 100, height: 100), radius: 8)
        let empty = try #require(CEFClipShape.path(bounds: bounds, clips: [disjoint]))
        #expect(CEFClipShape.showsNothing(empty))

        // Cutouts and rounded holes subtract cleanly even with no clips.
        let hole = CGRect(x: 20, y: 20, width: 60, height: 40)
        let roundedHole = CEFClipShape.RoundedRect(rect: CGRect(x: 120, y: 20, width: 80, height: 32), radius: 8)
        let withHoles = try #require(CEFClipShape.path(bounds: bounds, clips: [], cutouts: [hole], roundedHoles: [roundedHole]))
        #expect(!withHoles.contains(CGPoint(x: 50, y: 40)))
        #expect(!withHoles.contains(CGPoint(x: 160, y: 36)))
        #expect(withHoles.contains(CGPoint(x: 350, y: 250)))
    }
}
