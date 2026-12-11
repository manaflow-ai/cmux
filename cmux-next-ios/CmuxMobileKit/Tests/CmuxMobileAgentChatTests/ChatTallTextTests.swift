#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
import Foundation
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// An answer that was one paragraph of about 4,000 words drew blank (fleet pair, 2026-12-11: 3,000
/// words, 15,817 pt, drew; 4,000 words, 21,217 pt, did not; the text was all there for VoiceOver).
/// One `UILabel` draws all its text into one backing store, and past a size it gets none. So a
/// text run taller than `ChatTallText.limit` is laid out as several labels of whole lines
/// (`ChatTallText`), and a shorter one exactly as before.
@MainActor
@Suite struct ChatTallTextTests {
    static let environment = ChatNativeEnvironment(width: 362, category: .large, wrapCode: false)

    static func words(_ count: Int) -> String {
        let filler = ["the", "dialer", "retries", "after", "each", "relay", "answer", "with", "backoff", "capped", "at", "thirty", "seconds"]
        return (0..<count).map { $0 % 10 == 0 ? "w\($0)x" : filler[$0 % filler.count] }.joined(separator: " ")
    }

    static func paragraph(_ source: String, whole: Bool = false, environment: ChatNativeEnvironment = environment) throws -> ChatNativeLayout {
        let kind = ChatRow.Kind.block(messageID: "m", block: MarkdownBlock(id: 0, kind: .paragraph(source)))
        let layout = whole ? ChatNativeLayout.makeWhole(kind, id: "m#0", expanded: false, environment: environment)
            : ChatNativeLayout.make(kind, id: "m#0", expanded: false, environment: environment)
        return try #require(layout, "a paragraph is drawn natively")
    }

    static func texts(_ layout: ChatNativeLayout) -> [ChatNativeLayout.Text] {
        if case .drawn(let drawn) = layout.content { return drawn.texts }
        return []
    }

    /// A cut run's pieces: none taller than the limit, in order with no overlap inside the run's
    /// own frame, and their text is the run's, in order, with nothing lost or added but the line
    /// breaks the cuts fell on.
    static func check(_ pieces: [ChatNativeLayout.Text], of whole: ChatNativeLayout.Text, _ what: String, tight: Bool = true) {
        #expect(pieces.count > 1, "\(what): cut into pieces")
        for (index, piece) in pieces.enumerated() {
            #expect(piece.frame.height <= ChatTallText.limit, "\(what): piece \(index) is \(piece.frame.height) pt tall")
            #expect(piece.frame.height * 3 <= 16384, "\(what): piece \(index) fits a texture at 3x")
            #expect(piece.frame.minX == whole.frame.minX && piece.frame.width == whole.frame.width, "\(what): piece \(index) keeps the run's column")
            #expect(piece.continues == (index > 0), "\(what): piece \(index) continues the run")
            #expect((piece.spoken != nil) == (index == 0), "\(what): only the first piece carries the whole text")
            if index > 0 {
                let gap = piece.frame.minY - pieces[index - 1].frame.maxY
                #expect(gap >= -0.34, "\(what): piece \(index) starts \(gap) pt above the end of the one before")
                if tight { #expect(gap <= 12, "\(what): piece \(index) starts \(gap) pt after the one before, more than a line's spacing") }
            }
            // The piece's own frame is what a label of its text alone needs: no line is cut off.
            let needs = ChatNativeLayout.measureDrawn(piece.text, width: piece.frame.width).height
            #expect(abs(needs - piece.frame.height) < 0.01, "\(what): piece \(index) is laid out \(piece.frame.height) pt for text that draws \(needs) pt")
        }
        #expect(pieces.first?.spoken == whole.text.string, "\(what): the first piece is read as the whole run")
        #expect((pieces.first?.frame.minY ?? -1) >= whole.frame.minY - 0.01, "\(what): starts inside the run's frame")
        #expect((pieces.last?.frame.maxY ?? .infinity) <= whole.frame.maxY + 0.01, "\(what): ends inside the run's frame")
        // Same characters in the same order; only a line break at a cut may be gone.
        let joined = pieces.map(\.text.string).joined()
        let strip: (String) -> String = { $0.filter { !$0.isNewline } }
        #expect(strip(joined) == strip(whole.text.string), "\(what): the pieces hold the run's text")
        // Whole lines: each piece breaks into the lines it had in the run.
        let lines = pieces.reduce(0) { $0 + ChatNativeLayout.lineCount($1.text, width: whole.frame.width) }
        #expect(lines == ChatNativeLayout.lineCount(whole.text, width: whole.frame.width), "\(what): the pieces have the run's lines")
    }

    @Test func aParagraphUnderTheLimitIsLaidOutAsBefore() throws {
        for count in [1, 40, 300, 600] {
            let whole = try Self.paragraph(Self.words(count), whole: true)
            let made = try Self.paragraph(Self.words(count))
            #expect(whole.height <= ChatTallText.limit, "\(count) words is under the limit (\(whole.height) pt)")
            #expect(made.height == whole.height)
            let (a, b) = (Self.texts(made), Self.texts(whole))
            #expect(a.count == 1 && b.count == 1)
            #expect(a.first?.frame == b.first?.frame, "\(count) words: the same frame, to the pixel")
            #expect(a.first?.text.isEqual(to: b.first?.text ?? NSAttributedString()) == true)
            #expect(a.first?.continues == false && a.first?.spoken == nil)
        }
    }

    @Test(arguments: [2_000, 4_000, 6_000])
    func aVeryLongParagraphIsDrawnInPiecesOfWholeLines(count: Int) throws {
        let whole = try Self.paragraph(Self.words(count), whole: true)
        let made = try Self.paragraph(Self.words(count))
        #expect(whole.height > ChatTallText.limit, "\(count) words is over the limit (\(whole.height) pt)")
        #expect(made.height == whole.height, "\(count) words: the row is as tall as before (\(made.height) vs \(whole.height) pt)")
        let run = try #require(Self.texts(whole).first)
        Self.check(Self.texts(made), of: run, "\(count) words")
        print("CMUX_TALL_TEXT \(count) words: \(whole.height) pt in \(Self.texts(made).count) pieces: \(Self.texts(made).map { Int($0.frame.height) })")
    }

    /// Streaming into a paragraph: the row's height is the same function of its text on both
    /// sides of the limit, so growing past it moves nothing but the text's own end.
    @Test func crossingTheLimitChangesNoHeight() throws {
        var last: CGFloat = 0
        var crossed = false
        for count in stride(from: 1000, through: 1300, by: 10) {
            let whole = try Self.paragraph(Self.words(count), whole: true)
            let made = try Self.paragraph(Self.words(count))
            #expect(made.height == whole.height, "\(count) words")
            #expect(made.height >= last, "\(count) words: a longer paragraph is no shorter")
            last = made.height
            if Self.texts(made).count > 1 { crossed = true }
        }
        #expect(crossed, "the range crosses the limit (last height \(last) pt)")
    }

    /// Hard line breaks (a pasted log as an answer): a cut on one drops only that break.
    @Test func aLongAnswerOfHardLinesIsCutAtLineEnds() throws {
        let source = (0..<900).map { "line \($0): frame header mismatch at offset \($0 * 9)" }.joined(separator: "  \n")
        let whole = try Self.paragraph(source, whole: true)
        let made = try Self.paragraph(source)
        #expect(made.height == whole.height)
        let run = try #require(Self.texts(whole).first)
        #expect(whole.height > ChatTallText.limit)
        let lines = ChatTallText.Lines(run.text, width: run.frame.width)
        let pieces = Self.texts(made)
        print("CMUX_TALL_TEXT hard lines: frame \(run.frame.height) pt, drawn \(ChatNativeLayout.measureDrawn(run.text, width: run.frame.width).height) pt, lines \(lines.lines.count) in \(lines.height) pt, pieces \(pieces.map { "\(Int($0.frame.minY))+\(Int($0.frame.height))" })")
        Self.check(pieces, of: run, "900 hard lines", tight: false)
    }

    @Test func aPersonsVeryLongMessageIsDrawnInPieces() throws {
        let kind = ChatRow.Kind.prompt(text: Self.words(5_000), attachments: [], at: Date(), isLast: true)
        let whole = try #require(ChatNativeLayout.makeWhole(kind, id: "p", expanded: true, environment: Self.environment))
        let made = try #require(ChatNativeLayout.make(kind, id: "p", expanded: true, environment: Self.environment))
        #expect(made.height == whole.height)
        let run = try #require(Self.texts(whole).max { $0.frame.height < $1.frame.height })
        guard run.frame.height > ChatTallText.limit else {
            Issue.record("an opened 5,000-word message is over the limit (\(run.frame.height) pt)")
            return
        }
        let pieces = Self.texts(made).filter { $0.frame.minX == run.frame.minX && $0.frame.width == run.frame.width && $0.frame.height > 100 }
        Self.check(pieces, of: run, "a 5,000-word message")
        // The bubble and everything else in the row is where it was.
        if case .drawn(let a) = made.content, case .drawn(let b) = whole.content {
            #expect(a.boxes.map(\.frame) == b.boxes.map(\.frame))
            #expect(a.hits.map(\.frame) == b.hits.map(\.frame))
        }
    }

    @Test func veryLongCodeIsDrawnInPieces() throws {
        let code = (0..<2_000).map { "let value\($0) = retryDelay(attempt: \($0 % 7))" }.joined(separator: "\n")
        for wrap in [false, true] {
            let environment = ChatNativeEnvironment(width: 362, category: .large, wrapCode: wrap)
            let kind = ChatRow.Kind.block(messageID: "m", block: MarkdownBlock(id: 0, kind: .code(language: "swift", code: code, isClosed: true)))
            let made = try #require(ChatNativeLayout.make(kind, id: "m#0", expanded: true, environment: environment))
            let whole = try #require(ChatNativeLayout.makeWhole(kind, id: "m#0", expanded: true, environment: environment))
            guard case .code(let card) = made.content, case .code(let before) = whole.content else {
                Issue.record("a code block is a code card")
                continue
            }
            #expect(made.height == whole.height && card.bodySize == before.bodySize && before.bodyPieces.isEmpty)
            let run = ChatNativeLayout.Text(text: card.body, frame: CGRect(x: 16, y: 4, width: card.bodySize.width, height: card.bodySize.height))
            Self.check(card.bodyPieces, of: run, "2,000 lines of code, wrap \(wrap)")

            let cell = ChatNativeRowCell(frame: CGRect(x: 0, y: 0, width: 402, height: made.height))
            cell.apply(made, actions: ChatNativeActions())
            cell.layoutIfNeeded()
            let labels = Self.labels(in: cell.contentView).filter { ($0.attributedText?.string ?? "").contains("retryDelay") }
            #expect(labels.count == card.bodyPieces.count, "one label per piece (\(labels.count) for \(card.bodyPieces.count))")
            #expect(labels.allSatisfy { $0.bounds.height <= ChatTallText.limit })
            // Read once, whole.
            #expect(labels.filter { $0.accessibilityLabel == code }.count == 1)
        }
        // Short code keeps its one label.
        let short = ChatRow.Kind.block(messageID: "m", block: MarkdownBlock(id: 0, kind: .code(language: "swift", code: "let a = 1\nlet b = 2", isClosed: true)))
        let layout = try #require(ChatNativeLayout.make(short, id: "m#0", expanded: true, environment: Self.environment))
        if case .code(let card) = layout.content { #expect(card.bodyPieces.isEmpty) }
    }

    static func labels(in view: UIView) -> [UILabel] {
        view.subviews.flatMap { sub -> [UILabel] in
            guard !sub.isHidden else { return [] }
            return ((sub as? UILabel).map { [$0] } ?? []) + labels(in: sub)
        }
    }

    /// In the row: a label per piece, none taller than the limit, and assistive technologies get
    /// the paragraph as one element with all of its text and its links.
    @Test func theRowReadsACutParagraphOnceWhole() throws {
        let source = "See [the plan](https://example.com/plan) first. " + Self.words(4_000) + " Then [the log](https://example.com/log)."
        let made = try Self.paragraph(source)
        let whole = try Self.paragraph(source, whole: true)
        let run = try #require(Self.texts(whole).first)
        let cell = ChatNativeRowCell(frame: CGRect(x: 0, y: 0, width: 402, height: made.height))
        cell.apply(made, actions: ChatNativeActions())
        cell.layoutIfNeeded()
        let labels = Self.labels(in: cell.contentView)
        #expect(labels.count == Self.texts(made).count && labels.count > 1)
        #expect(labels.allSatisfy { $0.bounds.height <= ChatTallText.limit }, "no label is taller than the limit: \(labels.map(\.bounds.height))")
        let elements = (cell.contentView.accessibilityElements ?? cell.accessibilityElements ?? []).compactMap { $0 as? UILabel }
        #expect(elements.count == 1, "the paragraph is one element: \(elements.count)")
        #expect(elements.first?.accessibilityLabel == run.text.string, "with all of its text")
        #expect(elements.first?.accessibilityCustomActions?.map(\.name) == ["Open the plan", "Open the log"], "and the links of every piece")
        #expect(labels.filter(\.isAccessibilityElement).count == 1)

        // The same cell, reused for a short paragraph, is one plain label again.
        let short = try Self.paragraph("Ship it.")
        cell.prepareForReuse()
        cell.apply(short, actions: ChatNativeActions())
        let again = Self.labels(in: cell.contentView)
        #expect(again.count == 1 && again.first?.isAccessibilityElement == true && again.first?.accessibilityLabel == "Ship it.")
    }

    /// What one label draws where this runs: printed for the record, not asserted (the size that
    /// fails is the system's, and differs by device, scale and width).
    @Test func whatOneLabelDrawsHere() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.isHidden = false
        var report: [String] = []
        for height in [ChatTallText.limit, 8_000, 16_000, 21_217] as [CGFloat] {
            let label = UILabel(frame: CGRect(x: 20, y: 0, width: 362, height: height))
            label.numberOfLines = 0
            label.text = Self.words(Int(height / 5))
            label.layer.contentsScale = 3
            window.addSubview(label)
            label.setNeedsDisplay()
            label.layer.displayIfNeeded()
            report.append("\(Int(height)) pt: \(label.layer.contents != nil ? "backing store" : "none")")
            label.removeFromSuperview()
        }
        print("CMUX_TALL_LABEL_PROBE \(report.joined(separator: "; "))")
    }
}
#endif
