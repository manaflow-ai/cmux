#if os(iOS)
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// A long code card draws as labels of `pieceLines` lines, and a capped one only the pieces inside its
/// cap: a 420-line card was one 9,000 pt label, drawn whole each time it came on screen.
@MainActor @Suite struct CodeCardPiecesTests {
    func body(lines: Int) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 6
        let font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let code = (0..<lines).map { "let value\($0) = compute(\($0)) // line \($0)" }.joined(separator: "\n")
        return NSAttributedString(string: code, attributes: [.font: font, .paragraphStyle: paragraph])
    }

    @Test func aShortCardIsOneLabel() {
        let text = body(lines: 20)
        let (pieces, size) = ChatNativeLayout.codePieces(text, lineCount: 20, width: .greatestFiniteMagnitude, gap: 6,
                                                         through: .greatestFiniteMagnitude)
        #expect(pieces.count == 1)
        #expect(pieces[0].text.string == text.string)
        #expect(size == pieces[0].frame.size)
    }

    @Test func aLongCardIsPiecesThatJoinToItsCode() {
        let text = body(lines: 420)
        let (pieces, size) = ChatNativeLayout.codePieces(text, lineCount: 420, width: .greatestFiniteMagnitude, gap: 6,
                                                         through: .greatestFiniteMagnitude)
        #expect(pieces.count == 7)
        #expect(pieces.map(\.text.string).joined(separator: "\n") == text.string)
        for (above, below) in zip(pieces, pieces.dropFirst()) {
            #expect(abs(below.frame.minY - (above.frame.maxY + 6)) < 0.01, "each piece sits a line gap under the last")
        }
        #expect(abs(size.height - pieces.last!.frame.maxY) < 0.01)
        // About the height of the code laid out whole (each joint may differ by up to a line gap).
        let whole = ChatNativeLayout.measure(text, width: .greatestFiniteMagnitude).height
        #expect(abs(size.height - whole) <= CGFloat(pieces.count) * 7)
    }

    @Test func aCappedCardColoursOnlyItsFirstLines() {
        let code = (0..<1_200).map { "line \($0)" }.joined(separator: "\n")
        let prefix = ChatNativeLayout.prefix(code, lines: ChatNativeLayout.pieceLines)
        #expect(prefix.split(separator: "\n").count == ChatNativeLayout.pieceLines)
        #expect(code.hasPrefix(prefix))
        #expect(ChatNativeLayout.prefix("a\nb", lines: 60) == "a\nb")
    }

    @Test func aCappedCardLaysOutOnlyThePiecesInsideItsCap() {
        let text = body(lines: 420)
        let (pieces, _) = ChatNativeLayout.codePieces(text, lineCount: 420, width: .greatestFiniteMagnitude, gap: 6, through: 480)
        #expect(pieces.count == 1)
        #expect(pieces[0].frame.height >= 440)
    }
}
#endif
