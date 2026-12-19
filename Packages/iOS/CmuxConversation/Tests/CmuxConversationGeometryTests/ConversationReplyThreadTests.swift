#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import CmuxConversationGeometry

/// The inline reply's thread line, against Messages on an iPhone 17 Pro
/// Max (iOS 27, dark, 3x screenshot 2026-10-30, points): the line always
/// runs at the leading edge, x 34.0-38.0 (center 36 = 20 pt margin + 16),
/// arms end at x 69.7. An end on the trailing side is a level arm 2 pt
/// under its bubble's middle; an end on the leading side is the line
/// itself, meeting the bubble.
@Suite struct ConversationReplyThreadTests {
    typealias Thread = ConversationReplyThread
    let column: CGFloat = 20 + Thread.columnInset

    /// The path's ink: its bounding box widened by the 4 pt stroke.
    func ink(_ thread: Thread) -> CGRect {
        thread.path.copy(strokingWithWidth: Thread.lineWidth, lineCap: .round, lineJoin: .round, miterLimit: 10).boundingBoxOfPath
    }

    @Test func theirReplyToMyMessageTurnsOutOfMyQuoteAndDropsToTheirBubble() {
        // "Do u know how to do this properlyv" (incoming) under my "ill merge ok?" with "3 Replies".
        let quote = CGRect(x: 333, y: 247, width: 87.7, height: 29)
        let reply = CGRect(x: 20, y: 297, width: 295.7, height: 44)
        let thread = Thread.row(quote: quote, quoteSide: .trailing, reply: reply, replySide: .leading, columnX: column)
        let box = ink(thread)
        #expect(abs(box.minX - 34.33) < 0.5, "the line's outer edge, as Messages (34.0-34.7)")
        #expect(abs(box.maxX - 70.33) < 0.5, "the arm reaches x 69.7")
        #expect(abs(box.minY - 261.8) < 0.5, "the arm's top edge at the quote's middle (262.0)")
        // Within a point: the screenshot's bubble top (297.0) is its first
        // fully lit row, a hair under the frame edge the layout passes.
        #expect(abs(thread.bottom.y + Thread.lineWidth / 2 - 291.3) < 1, "the line's ink stops at 291.3, 5.7 pt above the reply")
        #expect(thread.top == .arm(y: quote.midY + Thread.armDrop))
    }

    @Test func myReplyToMyMessageIsABracketAtTheLeadingEdge() {
        // "we just need to get the release out…" (mine, two lines) under my "ill merge ok?".
        let quote = CGRect(x: 333, y: 521.3, width: 87.7, height: 29)
        let reply = CGRect(x: 109.7, y: 579.7, width: 309.3, height: 64.7)
        let thread = Thread.row(quote: quote, quoteSide: .trailing, reply: reply, replySide: .trailing, columnX: column)
        let box = ink(thread)
        #expect(abs(box.minX - 34.33) < 0.5)
        #expect(abs(box.maxX - 70.33) < 0.5)
        #expect(abs(box.minY - 536.3) < 0.7, "top arm at the quote's middle (536.3-540.0)")
        #expect(abs(box.maxY - 617.3) < 1.5, "bottom arm at the reply's middle (613.7-617.3)")
        #expect(thread.cornerRoom > 1.528_665 * Thread.bracketRadius, "room for both corners' whole curves")
    }

    @Test func myReplyToTheirMessageDropsFromTheirQuoteAndTurnsToMine() {
        // "still going" (mine) under their "how about the cmux cloud dogfooding".
        let quote = CGRect(x: 19.7, y: 679.3, width: 222, height: 29)
        let reply = CGRect(x: 319, y: 718, width: 100.3, height: 44)
        let thread = Thread.row(quote: quote, quoteSide: .leading, reply: reply, replySide: .trailing, columnX: column)
        let box = ink(thread)
        #expect(abs(box.minX - 34.33) < 0.5)
        #expect(abs(box.maxX - 70.33) < 0.5)
        #expect(abs(box.minY - 708.3) < 1.5, "starts at the quote's bottom (707.3)")
        #expect(abs(box.maxY - 744.0) < 0.7, "the arm at the reply's middle (740.3-744.0)")
    }

    @Test func theirReplyToTheirMessageIsAStraightLineBetweenThem() {
        let quote = CGRect(x: 20, y: 0, width: 200, height: 29)
        let reply = CGRect(x: 20, y: 41, width: 160, height: 44)
        let thread = Thread.row(quote: quote, quoteSide: .leading, reply: reply, replySide: .leading, columnX: column)
        let box = thread.path.boundingBoxOfPath
        #expect(box.width < 0.01, "a straight line")
        #expect(box.minY > quote.maxY && box.maxY < reply.minY, "between the two bubbles, touching neither")
    }

    @Test func aShortBracketKeepsItsTwoCornersApart() {
        let quote = CGRect(x: 300, y: 0, width: 120, height: 29)
        let reply = CGRect(x: 300, y: 33, width: 120, height: 20)
        let thread = Thread.row(quote: quote, quoteSide: .trailing, reply: reply, replySide: .trailing, columnX: column)
        #expect(thread.cornerRoom == (thread.bottom.y - thread.top.y) / 2)
        let middle = (thread.top.y + thread.bottom.y) / 2
        let points = elements(thread.path).flatMap(\.points)
        let upper = points.prefix(10), lower = points.suffix(10)
        #expect(upper.allSatisfy { $0.y <= middle + 0.001 }, "the upper corner stays in the upper half")
        #expect(lower.allSatisfy { $0.y >= middle - 0.001 }, "and the lower corner in the lower half")
        #expect(thread.path.boundingBoxOfPath.height > 0)
    }

    /// A path's elements with their points, for comparing with Messages' own.
    struct Element: Equatable {
        var type: CGPathElementType
        var points: [CGPoint]
    }

    func elements(_ path: CGPath) -> [Element] {
        var out: [Element] = []
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            let count: Int = switch element.type {
            case .moveToPoint, .addLineToPoint: 1
            case .addQuadCurveToPoint: 2
            case .addCurveToPoint: 3
            default: 0
            }
            out.append(Element(type: element.type, points: (0 ..< count).map { element.points[$0] }))
        }
        return out
    }

    /// Every point of `path` against `expected` (x and y in turn), within a third of a pixel at 3x.
    func expectPoints(_ path: CGPath, _ expected: [CGFloat], _ comment: Comment) {
        let got = elements(path).flatMap(\.points).flatMap { [$0.x, $0.y] }
        #expect(got.count == expected.count, comment)
        for (index, pair) in zip(got, expected).enumerated() {
            #expect(abs(pair.0 - pair.1) < 0.12, "\(comment): coordinate \(index) is \(pair.0), Messages has \(pair.1)")
        }
    }

    /// One path element's points against Messages' (0.12 pt: its dump rounds to hundredths).
    func expectPoints(_ got: [CGPoint], _ expected: [(Double, Double)], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(got.count == expected.count, sourceLocation: sourceLocation)
        for (point, want) in zip(got, expected) {
            #expect(abs(point.x - want.0) < 0.12 && abs(point.y - want.1) < 0.12, "\(point) where Messages has \(want)", sourceLocation: sourceLocation)
        }
    }

    /// `CKReplyLineView`'s own path above a reply of theirs to a quote of mine
    /// (simulator Messages, iOS 26.5, iPhone 17 Pro, 2026-12-10): the arm at
    /// y 865, the line's end 25.33 pt under it at 890.33, the line at x 32.
    @Test func theCornerOutOfMyQuoteIsMessagesOwnCurve() {
        let thread = Thread(columnX: 32, top: .arm(y: 865), bottom: .cap(y: 890.33))
        expectPoints(thread.path, [
            64, 865,
            54.86, 865, 50.24, 865, 45.26, 866.57,
            39.83, 868.55, 35.55, 872.83, 33.57, 878.26,
            32, 883.24, 32, 887.86, 32, 890.33,
            32, 890.33,
        ], "the corner under an arm")
        let curves = elements(thread.path).filter { $0.type == .addCurveToPoint }
        #expect(curves.count == 3, "UIKit's rounded-rectangle corner: three cubic pieces, no straight arm before them")
    }

    /// And its path from under a bubble of theirs to my reply: the line
    /// starts at y 687, the arm is 21.33 pt under it at 708.33.
    @Test func theCornerIntoMyReplyIsMessagesOwnCurve() {
        let thread = Thread(columnX: 32, top: .cap(y: 687), bottom: .arm(y: 708.33))
        expectPoints(thread.path, [
            32, 687,
            32, 687,
            32, 687, 32, 690.10, 33.57, 695.07,
            35.55, 700.50, 39.83, 704.78, 45.26, 706.76,
            50.24, 708.33, 54.86, 708.33, 64, 708.33,
        ], "the corner into an arm")
    }

    /// With more room than the curve needs (1.53 radii, 32.1 pt) the rest is straight line.
    @Test func aTallLineRunsStraightBeyondItsCorner() {
        let thread = Thread(columnX: 32, top: .arm(y: 100), bottom: .cap(y: 200))
        let parts = elements(thread.path)
        #expect(parts.map(\.type) == [.moveToPoint, .addCurveToPoint, .addCurveToPoint, .addCurveToPoint, .addLineToPoint])
        #expect(abs(parts[3].points[2].y - (100 + 1.528_665 * 21)) < 0.01, "the curve ends 32.1 pt under the arm")
        #expect(parts[4].points[0] == CGPoint(x: 32, y: 200))
    }

    /// The real phone's short corner (a reply right under its quote, iPhone 17
    /// Pro Max screenshot of Messages, 2026-12-09, 3x): the line's ink ends in
    /// a round cap centered 1.6 pt right of the column and 13.1 to 13.3 pt
    /// under the arm, still turning. That is where the corner's second piece
    /// ends; the third, which would bring it to the column, has no room.
    @Test func aShortCornerEndsStillTurningBesideTheColumn() {
        for span in [13.0, 13.33, 13.7] as [CGFloat] {
            let thread = Thread(columnX: 36, top: .arm(y: 49), bottom: .cap(y: 49 + span))
            let parts = elements(thread.path)
            #expect(parts.map(\.type) == [.moveToPoint, .addCurveToPoint, .addCurveToPoint], "two pieces and no line at \(span)")
            #expect(parts[0].points[0] == CGPoint(x: 68, y: 49), "the curve starts at the arm's end")
            let end = parts[2].points[2]
            #expect(abs(end.x - 37.57) < 0.01, "1.57 pt right of the column")
            #expect(abs(end.y - (49 + min(span, 13.26))) < 0.01)
            #expect(parts.flatMap(\.points).allSatisfy { $0.y <= 49 + span + 0.001 }, "nothing reaches past the line's end")
        }
    }

    /// With room past the second piece's end the third brings the line to its column.
    @Test func aCornerWithRoomReachesTheColumn() {
        let thread = Thread(columnX: 36, top: .arm(y: 49), bottom: .cap(y: 49 + 14))
        let parts = elements(thread.path)
        #expect(parts.filter { $0.type == .addCurveToPoint }.count == 3)
        #expect(parts.last?.points.last == CGPoint(x: 36, y: 63))
    }

    /// The mirrored short corner, into an arm: it starts beside the column, with no line above it.
    @Test func aShortCornerIntoAnArmStartsBesideTheColumn() {
        let thread = Thread(columnX: 36, top: .cap(y: 100), bottom: .arm(y: 113))
        let parts = elements(thread.path)
        #expect(parts.last?.type == .addCurveToPoint)
        #expect(parts.last?.points.last == CGPoint(x: 68, y: 113), "it ends at the arm's end")
        let start = parts[parts.count - 3].points[0]
        #expect(parts[parts.count - 3].type == .moveToPoint)
        #expect(abs(start.x - 37.57) < 0.01 && abs(start.y - 100) < 0.01)
    }

    /// Messages' own line beside my two replies and above their third (iOS 27.2,
    /// iPhone 17 Pro, column 32): straight past "Sounds good", one loop beside
    /// "Want me to grab a table outside" (593.73 to 634.07, middle 613.90), and
    /// an end 7 pt above "Perfect see you" (643.67).
    @Test func theLineLoopsOnceBesideMyReplyBeforeTheirs() {
        let loop = Thread.Loop(top: 593.73, middle: 613.90, bottom: 634.07)
        let thread = Thread(columnX: 32, top: .cap(y: 528.67), bottom: .cap(y: 636.67), loop: loop)
        let parts = elements(thread.path)
        #expect(parts.map(\.type) == [.moveToPoint, .addLineToPoint] + Array(repeating: .addCurveToPoint, count: 6) + [.addLineToPoint])
        expectPoints(parts[1].points, [(32, 593.73)])
        expectPoints(parts[2].points, [(32, 601.23), (33.65, 610.25), (34.75, 613.90)])
        expectPoints(parts[3].points, [(35.85, 617.54), (38.25, 620.50), (41.90, 620.50)])
        expectPoints(parts[4].points, [(45.55, 620.50), (48.50, 617.54), (48.50, 613.90)])
        expectPoints(parts[5].points, [(48.50, 610.25), (45.55, 607.30), (41.90, 607.30)])
        expectPoints(parts[6].points, [(38.25, 607.30), (35.85, 610.25), (34.75, 613.90)])
        expectPoints(parts[7].points, [(33.65, 617.54), (32, 626.57), (32, 634.07)])
        expectPoints(parts[8].points, [(32, 636.67)])
    }

    /// After the loop Messages ends the line 7 pt above their reply, which is
    /// 3 pt under my reply's body and short of the row's bottom, where the
    /// tail hangs (iOS 27.2: "Beta two" ends at 536.67 and its row at 543.50,
    /// the line at 539.67, "Beta three theirs" starts its row at 546.67).
    @Test func afterALoopTheLineEndsSevenPointsAboveTheirReply() {
        let nextEnd = 0 - Thread.replyGap
        let short = Thread.shortfall(beforeNextRowAfter: 546.67 - 543.50, nextEnd: nextEnd)
        #expect(abs((543.50 - short) - 539.67) < 0.01)
        // Their row with a name above its bubble carries the line on itself.
        #expect(Thread.shortfall(beforeNextRowAfter: 3.17, nextEnd: 18 - Thread.replyGap) == 0)
    }

    /// Under my quote the corner comes first and the loop after it (Messages,
    /// iOS 27.2: the arm at 370, the corner's end at 402.10, the loop beside
    /// "Beta two" from 454.67).
    @Test func aLoopUnderMyQuoteFollowsItsCorner() {
        let loop = Thread.Loop(beside: CGRect(x: 300, y: 454.67, width: 77, height: 40.33))
        let thread = Thread(columnX: 32, top: .arm(y: 370), bottom: .cap(y: 498), loop: loop)
        let parts = elements(thread.path)
        #expect(parts.map(\.type) == [.moveToPoint] + Array(repeating: .addCurveToPoint, count: 3) + [.addLineToPoint] + Array(repeating: .addCurveToPoint, count: 6) + [.addLineToPoint])
        expectPoints(parts[3].points, [(32, 388.24), (32, 392.86), (32, 402.10)])
        expectPoints(parts[4].points, [(32, 454.67)])
        expectPoints(parts[5].points, [(32, 462.17), (33.65, 471.185), (34.75, 474.835)])
        expectPoints(parts[11].points, [(32, 498)])
    }

    /// A corner right above a loop's bubble stops at the bubble's top.
    @Test func aCornerHasNoMoreRoomThanTheLoopsStart() {
        let loop = Thread.Loop(top: 120, middle: 140, bottom: 160)
        let thread = Thread(columnX: 32, top: .arm(y: 100), bottom: .cap(y: 170), loop: loop)
        #expect(thread.cornerRoom == 20)
        let parts = elements(thread.path)
        #expect(parts[3].points[2] == CGPoint(x: 32, y: 120), "the corner ends where the loop starts")
    }

    /// From my quote to their reply under "2 Replies" Messages draws the corner
    /// alone (iOS 27.2: the arm at 873, the line's end at 905.10, the reply at
    /// 913.33): no line runs on to 7 pt above the reply.
    @Test func theLineFromMyQuoteToTheirReplyIsTheCornerAlone() {
        let quote = CGRect(x: 271.67, y: 858, width: 104.33, height: 26)
        let reply = CGRect(x: 25, y: 913.33, width: 65.33, height: 40.33)
        let thread = Thread.row(quote: quote, quoteSide: .trailing, reply: reply, replySide: .leading, columnX: 32)
        #expect(thread.top == .arm(y: 873))
        #expect(abs(thread.bottom.y - 905.10) < 0.01)
        let parts = elements(thread.path)
        expectPoints(parts[3].points, [(32, 891.24), (32, 895.86), (32, 905.10)])
        #expect(abs((parts.last?.points.last?.y ?? 0) - 905.10) < 0.01)
    }

    @Test func aGroupReplyStopsAboveTheRepliersAvatar() {
        let quote = CGRect(x: 59, y: 0, width: 200, height: 29)
        let reply = CGRect(x: 59, y: 50, width: 160, height: 44)
        let thread = Thread.row(quote: quote, quoteSide: .leading, reply: reply, replySide: .leading, columnX: 36, replyAvatarTop: 62)
        #expect(thread.columnX == 36)
        #expect(thread.bottom == .cap(y: 50 - Thread.replyGap), "the bubble is higher than the avatar")
    }
}
