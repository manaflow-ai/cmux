import CoreGraphics
import Testing
@testable import CmuxMobileSupport

/// `ChatOpenStillMeter` (I36): a chat that opens is drawn where it rests from its first frame.
struct ChatOpenStillTests {
    private static let frame = 1.0 / 60

    @Test func aChatDrawnWhereItRestsHasNoMoves() {
        var meter = ChatOpenStillMeter()
        meter.open(at: 0)
        for index in 0..<120 {
            meter.add(time: Double(index) * Self.frame, row: 41, y: 612, still: true)
        }
        #expect(meter.opens == 1)
        #expect(meter.frames == 119)
        #expect(meter.moves == 0)
    }

    @Test func aSawtoothOnOpenCountsEveryStep() {
        // Aziz's recording, 2026-12-03 19:38: the rows slid down 30 to 40 pt a frame and snapped back
        // about 115 pt every third frame.
        var meter = ChatOpenStillMeter()
        meter.open(at: 0)
        let ys: [CGFloat] = [400, 437, 477, 362, 402, 441, 321, 347, 366, 379, 384, 384]
        for (index, y) in ys.enumerated() {
            meter.add(time: Double(index) * Self.frame, row: 41, y: y, still: true)
        }
        #expect(meter.moves == 10)
        #expect(meter.largest == 120)
        #expect(meter.travel > 400)
        #expect(meter.log.count == 8)
    }

    @Test func aRowThatChangesIsNotCompared() {
        var meter = ChatOpenStillMeter()
        meter.open(at: 0)
        meter.add(time: 0, row: 40, y: 500, still: true)
        // The newest row drawn is another one now (a row scrolled in): no step to judge.
        meter.add(time: Self.frame, row: 41, y: 620, still: true)
        meter.add(time: 2 * Self.frame, row: 41, y: 620, still: true)
        #expect(meter.frames == 1)
        #expect(meter.moves == 0)
    }

    @Test func framesTheReaderMovesAreNotJudged() {
        var meter = ChatOpenStillMeter()
        meter.open(at: 0)
        meter.add(time: 0, row: 41, y: 600, still: true)
        // The keyboard rises and the content rides the composer.
        meter.add(time: Self.frame, row: 41, y: 560, still: false)
        meter.add(time: 2 * Self.frame, row: 41, y: 500, still: false)
        // Resting again: judged from here.
        meter.add(time: 3 * Self.frame, row: 41, y: 300, still: true)
        meter.add(time: 4 * Self.frame, row: 41, y: 300, still: true)
        #expect(meter.frames == 1)
        #expect(meter.moves == 0)
    }

    @Test func onlyTheFirstSecondsAfterAnOpenAreJudged() {
        var meter = ChatOpenStillMeter()
        meter.open(at: 10)
        meter.add(time: 10 + ChatOpenStillMeter.window + 0.1, row: 41, y: 300, still: true)
        meter.add(time: 10 + ChatOpenStillMeter.window + 0.2, row: 41, y: 280, still: true)
        #expect(meter.frames == 0)
        // Before any chat opened, and after it closed, nothing is judged either.
        var idle = ChatOpenStillMeter()
        idle.add(time: 0, row: 1, y: 0, still: true)
        idle.add(time: Self.frame, row: 1, y: 40, still: true)
        #expect(idle.frames == 0)
        idle.open(at: 1)
        idle.close()
        idle.add(time: 1.1, row: 1, y: 0, still: true)
        idle.add(time: 1.2, row: 1, y: 40, still: true)
        #expect(idle.frames == 0)
    }

    @Test func subPointStepsAreWithinTolerance() {
        var meter = ChatOpenStillMeter()
        meter.open(at: 0)
        meter.add(time: 0, row: 3, y: 100, still: true)
        meter.add(time: Self.frame, row: 3, y: 100.4, still: true)
        meter.add(time: 2 * Self.frame, row: 3, y: 100, still: true)
        #expect(meter.frames == 2)
        #expect(meter.moves == 0)
        meter.reset()
        #expect(meter.opens == 0)
    }
}
