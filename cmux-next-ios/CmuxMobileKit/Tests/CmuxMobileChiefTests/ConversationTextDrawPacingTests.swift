#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxConversationUI

/// While the transcript moves, a row's text label asks before it draws: a turn of the main
/// thread draws two rows' text and what fits in half a display frame, and the labels put off
/// are drawn in the next frame. A status-bar tap showed a screen of new rows in one frame and
/// drew every one's text in it: the display stood still for 45 to 283 ms where the scroll
/// began (Chief bench `top-tap`, 2026-12-12).
@MainActor
@Suite(.serialized)
struct ConversationTextDrawPacingTests {
    /// A pacer with a clock the test moves, and no watch on the run loop.
    final class Clock {
        var time = 100.0
    }

    static func pacer(_ clock: Clock) -> ConversationTextDrawPacer {
        let pacer = ConversationTextDrawPacer(watchesRunLoop: false)
        pacer.now = { clock.time }
        return pacer
    }

    static func label(_ pacer: ConversationTextDrawPacer?) -> ConversationEffectLabel {
        let label = ConversationEffectLabel(frame: CGRect(x: 0, y: 0, width: 200, height: 24))
        label.attributedText = NSAttributedString(
            string: "A line of text",
            attributes: [.font: UIFont.systemFont(ofSize: 17), .foregroundColor: UIColor.black]
        )
        label.drawPacer = pacer
        return label
    }

    /// Whether `label` put ink down when asked to draw now.
    static func draws(_ label: ConversationEffectLabel) -> Bool {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let image = UIGraphicsImageRenderer(bounds: label.bounds, format: format).image { _ in
            label.drawText(in: label.bounds)
        }
        guard let data = image.cgImage?.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return false }
        let length = CFDataGetLength(data)
        // Alpha is one byte of every four: any ink at all leaves some.
        return stride(from: 0, to: length, by: 1).contains { bytes[$0] != 0 }
    }

    @Test func aTurnThatRanLateDrawsTwoRowsAndPutsTheRestOff() {
        let clock = Clock()
        let pacer = Self.pacer(clock)
        let labels = (0..<5).map { _ in Self.label(pacer) }
        pacer.transcriptMoved()
        pacer.beginTurn()
        // The turn made a screen of cells first: 11 ms of a 16.7 ms frame are gone.
        clock.time += 0.011
        #expect(labels.map { Self.draws($0) } == [true, true, false, false, false])
        #expect(pacer.waitingCount == 3)
        #expect(pacer.putOffCount == 3)
    }

    @Test func theNextFrameDrawsTheRowsPutOff() {
        let clock = Clock()
        let pacer = Self.pacer(clock)
        let labels = (0..<5).map { _ in Self.label(pacer) }
        pacer.transcriptMoved()
        pacer.beginTurn()
        clock.time += 0.011
        _ = labels.map { Self.draws($0) }
        // The display's next frame: the labels put off are asked to draw again, in a turn
        // that has done nothing else.
        clock.time += 0.006
        pacer.beginTurn()
        pacer.drawWaiting()
        #expect(pacer.waitingCount == 0)
        #expect(labels[2...].allSatisfy { $0.layer.needsDisplay() })
        #expect(labels[2...].map { Self.draws($0) } == [true, true, true])
        #expect(pacer.waitingCount == 0)
    }

    @Test func aTranscriptAtRestDrawsEveryRowAtOnce() {
        let clock = Clock()
        let pacer = Self.pacer(clock)
        let labels = (0..<5).map { _ in Self.label(pacer) }
        // A conversation that opens: nothing has moved.
        pacer.beginTurn()
        clock.time += 0.011
        #expect(labels.map { Self.draws($0) } == [true, true, true, true, true])
        #expect(pacer.putOffCount == 0)
    }

    @Test func aRowScrollingInEarlyInItsTurnIsDrawnAtOnce() {
        let clock = Clock()
        let pacer = Self.pacer(clock)
        let labels = (0..<3).map { _ in Self.label(pacer) }
        pacer.transcriptMoved()
        pacer.beginTurn()
        // A reader's scroll: a few rows, 2 ms into the turn.
        clock.time += 0.002
        #expect(labels.map { Self.draws($0) } == [true, true, true])
        #expect(pacer.putOffCount == 0)
    }

    @Test func aLabelOutsideATranscriptDrawsWhenAsked() {
        let label = Self.label(nil)
        #expect(Self.draws(label))
    }

    @Test func aMessageRowsTextWaitsItsTurnWithTheSharedPacer() {
        let cell = MessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: 60))
        #expect(cell.textLabel.drawPacer === ConversationTextDrawPacer.shared)
    }
}
#endif
