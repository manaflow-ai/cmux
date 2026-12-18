import AppKit
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// `PaneCommitMotionTests`, an even split: the new pane takes its room from the two panes beside it, which both get
/// smaller (the default split sizing gives each pane of the row an equal share). At each moment of the move the new
/// pane and each neighbour draw side by side: not at one place, and with no ground between them that the move opens.
extension PaneCommitMotionTests {
    /// The ground inside the panes' bounding rect that no pane draws at `moment`. A pane that the motion hides then draws
    /// nothing, and one with less than no room is a fault of its own (``picture(on:at:)``).
    static func bare(on screen: ScreenContentView, at moment: [String: Double]) -> CGFloat {
        let rects = picture(on: screen, at: moment).drawing.values.map(\.rect)
        let around = rects.reduce(CGRect.null) { $0.union($1) }
        let columns = Set(rects.flatMap { [$0.minX, $0.maxX] }).sorted(), rows = Set(rects.flatMap { [$0.minY, $0.maxY] }).sorted()
        var area: CGFloat = 0
        for (left, right) in zip(columns, columns.dropFirst()) where right - left > 0.01 {
            for (top, bottom) in zip(rows, rows.dropFirst()) where bottom - top > 0.01 {
                let middle = CGPoint(x: (left + right) / 2, y: (top + bottom) / 2)
                if around.contains(middle), !rects.contains(where: { $0.contains(middle) }) { area += (right - left) * (bottom - top) }
            }
        }
        return area
    }

    /// One act alone, with no second act: [a, c] at a half each becomes [a, b, c] at a third each.
    @Test func aSplitOfTwoEvenPanesKeepsOnePictureAtEachPoint() throws {
        let (harness, screen) = try Self.resting(Commit.screen(Self.row(["a", "c"])), focused: "a")
        defer { harness.window.closeAfterTest() }
        Self.show(Commit.screen(Self.row(["a", "b", "c"])), in: harness)
        try #require(Self.inFlight(screen), "SETUP: the split shows in one frame")
        Self.expectOnePicture(on: screen, "an even split")
    }

    /// A check of the oracle, not of the product: it takes the product's moves off the new pane and puts its own on it.
    /// When the new pane starts with no width at the old boundary of its two neighbours and each of its edges goes with
    /// the neighbour's edge on that neighbour's spring, the oracle reads no two pictures at one place and opens no ground
    /// at any moment. The product's start is checked by ``aSplitOfTwoEvenPanesKeepsOnePictureAtEachPoint()``.
    @Test func theOracleReadsOnePictureAndNoGroundForAHandMadeStartAtTheOldBoundary() throws {
        let (harness, screen) = try Self.resting(Commit.screen(Self.row(["a", "c"])), focused: "a")
        defer { harness.window.closeAfterTest() }
        Self.show(Commit.screen(Self.row(["a", "b", "c"])), in: harness)
        let hosts = Self.hosts(of: screen)
        let new = try #require(hosts["b"]?.layer), left = try #require(hosts["a"]?.layer), right = try #require(hosts["c"]?.layer)
        let act = try #require(Self.acts(on: screen).last, "SETUP: the split shows in one frame")
        let spring = try #require(left.animation(forKey: act + ".bounds.size") as? CASpringAnimation, "SETUP: the left pane does not move")
        // The old boundary: the middle of the ground between the neighbours before the act.
        let boundary = (Self.frame(of: left, at: [act: 0]).maxX + Self.frame(of: right, at: [act: 0]).minX) / 2
        // Every move of the new pane goes (its act's and any other): it gets only the hand-made one.
        for key in new.animationKeys() ?? [] {
            guard let path = (new.animation(forKey: key) as? CABasicAnimation)?.keyPath, path.hasPrefix("position") || path.hasPrefix("bounds") else { continue }
            new.removeAnimation(forKey: key)
        }
        let place = Self.frame(of: new, at: [:])
        let moves: [(path: String, from: NSValue, to: NSValue)] = [
            ("position", NSValue(point: CGPoint(x: boundary - new.position.x, y: 0)), NSValue(point: .zero)),
            ("bounds.size", NSValue(size: CGSize(width: -place.width, height: 0)), NSValue(size: .zero)),
        ]
        for move in moves {
            let animation = try #require(spring.copy() as? CASpringAnimation)
            animation.keyPath = move.path
            animation.fromValue = move.from
            animation.toValue = move.to
            animation.isAdditive = true
            new.add(animation, forKey: act + "." + move.path)
        }
        let start = Self.frame(of: new, at: [act: 0])
        try #require(abs(start.width) < 0.5 && abs(start.midX - boundary) < 0.5, "SETUP: the hand-made start is \(start), not no width at \(boundary)")
        let slack = screen.bounds.width + screen.bounds.height, rest = Self.bare(on: screen, at: [act: 10])
        for moment in Self.moments(on: screen) {
            let double = Self.doubled(on: screen, at: moment), ground = Self.bare(on: screen, at: moment)
            #expect(double.area <= slack && ground <= rest + slack,
                    "at \(Int(((moment[act] ?? 0) * 1000).rounded())) ms: \(Int(double.area)) pt2 of two pictures (\(double.panes.map(\.rawValue).sorted())), \(Int(ground)) pt2 of ground (at rest \(Int(rest)))")
            let roomless = Self.picture(on: screen, at: moment).roomless
            #expect(roomless.isEmpty, "at \(Int(((moment[act] ?? 0) * 1000).rounded())) ms a pane shows with less than no room: \(roomless)")
        }
    }
}
