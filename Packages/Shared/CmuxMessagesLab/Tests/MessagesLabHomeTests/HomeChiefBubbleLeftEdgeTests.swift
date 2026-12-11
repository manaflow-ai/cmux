import CmuxHomeCore
import CoreGraphics
import Foundation
import Testing
@testable import MessagesLabHome

/// Issue 66303 (user, 2026-11-28, on a Chief reply drawn as a text bubble, a table and a text bubble: "we need it to
/// not be centered, it needs to be aligned left like all of the other chief messages"). Every frame of a Chief
/// reply starts at the sender's leading edge whatever its content (words, a table card, a fenced code block, a
/// picture), at every width, and my own frames stay on the right. Each case maps a real Chief message through
/// `ProjectionCore` and `RowBuilder` and finds where the drawn row's ink starts, so a card that centers itself inside
/// its full-width row (``HomeTableGrid`` did, from PR 50442) fails here even though its row's frame is in place.
@MainActor @Suite(.serialized) struct HomeChiefBubbleLeftEdgeTests {
    typealias M = HomeMediaPreviewTests
    static let widths: [CGFloat] = [560, 900, 1400]

    init() {
        HomeMarkdownPolicy.install()
        HomeTableRowProvider.reinstall()
    }

    /// A narrow table (far narrower than a wide window's row), a fenced code block and words around them.
    static let reply = """
    Here is where the agents are.

    | Agent | State |
    |---|---|
    | a42 | building |
    | a49 | done |

    The fix is one line:

    ```swift
    let lead: CGFloat = 0
    ```
    """

    /// The rows of one message from `author`: `reply` and a 1200 x 600 px picture.
    static func rows(author: ParticipantID, width: CGFloat) throws -> [RowSpec] {
        let dir = try M.folder()
        let shot = try M.png(1200, 600, in: dir, name: "shot.png")
        var core = ProjectionCore(me: M.me)
        core.media = { $0 == "shot" ? shot.absoluteString : nil }
        let parts: [MessagePart] = [
            .text(reply),
            .attachment(AttachmentRef(hash: "shot", name: "shot.png", mimeType: "image/png", byteCount: 9_000, width: 1200, height: 600)),
        ]
        let item = TranscriptItem(key: IdempotencyKey("k1"), seq: Seq(1), author: author, parts: parts,
                                  createdAt: Replay.base.addingTimeInterval(2), delivery: .committed, messageID: MessageID("msg_1"))
        let (conv, _) = core.install(M.id, items: [item], summary: M.summary())
        return RowBuilder.rows(AppState(conversation: conv), messages: conv.messages, now: Replay.base.addingTimeInterval(60), width: width)
    }

    static func parts(_ rows: [RowSpec]) -> [(spec: RowSpec, row: PartRow)] {
        rows.compactMap { spec in
            guard case let .part(p) = spec.kind else { return nil }
            return (spec, p)
        }
    }

    enum Kind: String { case text, table, code, picture }

    static func kind(_ row: PartRow) -> Kind? {
        switch row.part {
        case .custom(let c) where c.kind == HomeTableRowProvider.kind: return .table
        case .attachment(let a) where a.kind == "image": return .picture
        // The Chief's markdown drops the fence lines and marks the code with a "code" run (HomeMarkdown); my plain
        // text keeps the fences.
        case .text(let t, let runs):
            return t.contains("```") || runs.contains { $0.style?.contains("code") == true } ? .code : .text
        default: return nil
        }
    }

    /// The first and last columns (row coordinates, whole points) the row draws ink in, at or right of `from`.
    static func ink(_ spec: RowSpec, from: CGFloat = 0) throws -> (first: CGFloat, last: CGFloat)? {
        let size = CGSize(width: spec.width, height: spec.height + 2 * RowDraw.margin)
        let image = try #require(WideBitmap.make(size: size, scale: 1, opaque: false) { ctx in RowDraw.drawStatic(spec, ctx, windowY: .nan) })
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        #expect(drawn)
        let columns = (max(0, Int(from.rounded(.up)))..<w).filter { x in (0..<h).contains { pixels[($0 * w + x) * 4 + 3] > 8 } }
        guard let first = columns.first, let last = columns.last else { return nil }
        return (CGFloat(first), CGFloat(last))
    }

    @Test(arguments: widths) func everyChiefFrameStartsAtTheLeadingEdgeWhateverItHolds(width: CGFloat) throws {
        let rows = Self.parts(try Self.rows(author: M.chief, width: width))
        let kinds = rows.compactMap { Self.kind($0.row) }
        for k in [Kind.text, .table, .code, .picture] { #expect(kinds.contains(k), "the reply maps a \(k.rawValue) row: \(kinds)") }
        for (spec, row) in rows {
            guard let k = Self.kind(row) else { continue }
            #expect(!row.outgoing, "the Chief's \(k.rawValue) row is on the Chief's side")
            let edge = Fixture.leftEdge + row.cmuxIndent
            #expect(RowDraw.bodyRect(spec).minX == edge, "the \(k.rawValue) frame starts at \(RowDraw.bodyRect(spec).minX), the edge is \(edge)")
            // A run's last frame has the sender's avatar beside it, in the avatar column: look right of it.
            let from = row.cmuxAvatar == nil ? 0 : SenderAvatar.left + SenderAvatar.diameter + 1
            let drawn = try #require(try Self.ink(spec, from: from), "the \(k.rawValue) row draws")
            #expect(abs(drawn.first - edge) <= 1, "at \(width) pt the \(k.rawValue) row draws from x \(drawn.first), the edge is \(edge)")
        }
    }

    @Test(arguments: widths) func myOwnFramesStayOnTheRight(width: CGFloat) throws {
        let rows = Self.parts(try Self.rows(author: M.me, width: width))
        #expect(!rows.isEmpty)
        for (spec, row) in rows {
            guard let k = Self.kind(row), k != .table else { continue }
            #expect(row.outgoing, "my \(k.rawValue) row is on my side")
            #expect(abs(RowDraw.bodyRect(spec).maxX - spec.metrics.rightEdge) < 0.01, "my \(k.rawValue) frame ends at the right edge")
        }
    }
}
