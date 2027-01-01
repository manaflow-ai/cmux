@testable import CmuxNextDictation
import CoreMedia
import Testing

struct SpeechAnalyzerResultAccumulatorPerfTests {
    private static func range(_ start: Double, _ duration: Double) -> CMTimeRange {
        CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 1_000),
            duration: CMTime(seconds: duration, preferredTimescale: 1_000)
        )
    }

    private static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1_000)
    }

    @Test func maintainsSortedOrderAcrossOutOfOrderSegmentsAndIncrementalFinalization() {
        var accumulator = SpeechAnalyzerResultAccumulator()

        // Out-of-order segments before finalization reaches any segment end.
        let initial = accumulator.consume(.init(
            segments: [
                .init(text: " world", range: Self.range(1.0, 1.0)),
                .init(text: "hello", range: Self.range(0.0, 1.0)),
            ],
            finalizationTime: Self.time(0.5)
        ))
        #expect(initial == [.partial("hello world")])

        // Advance finalization past the first segment only.
        let committedFirst = accumulator.consume(.init(
            segments: [
                .init(text: "!", range: Self.range(2.0, 0.5)),
            ],
            finalizationTime: Self.time(1.0)
        ))
        #expect(committedFirst == [.final("hello"), .partial(" world!")])

        // Finish flushes remaining sorted segments without duplicating committed audio.
        let flushed = accumulator.finish()
        #expect(flushed == [.final(" world"), .final("!")])
    }

    @Test func stripsCommittedPrefixesWithAndWithoutSpacesAcrossOverlappingRevisions() {
        var accumulator = SpeechAnalyzerResultAccumulator()

        let first = accumulator.consume(.init(
            segments: [
                .init(text: "hello", range: Self.range(0.0, 1.0)),
                .init(text: "world", range: Self.range(1.0, 1.0)),
            ],
            finalizationTime: Self.time(2.0)
        ))
        #expect(first == [.final("hello"), .final("world")])

        // Overlapping revision joined with a space strips the committed prefix cleanly.
        let revised = accumulator.consume(.init(
            segments: [
                .init(text: "hello world again", range: Self.range(0.0, 3.0)),
            ],
            finalizationTime: Self.time(3.0)
        ))
        #expect(revised == [.final(" again")])

        // Exact repeated range without a new suffix is suppressed.
        let duplicate = accumulator.consume(.init(
            segments: [
                .init(text: "hello world again", range: Self.range(0.0, 3.0)),
            ],
            finalizationTime: Self.time(3.0)
        ))
        #expect(duplicate.isEmpty)
    }

    @Test func preservesEnclosingSegmentWhenNarrowerTailArrivesAndClearsOnEmptyRange() {
        var accumulator = SpeechAnalyzerResultAccumulator()

        let broad = accumulator.consume(.init(
            segments: [.init(text: "alpha beta", range: Self.range(0.0, 2.0))],
            finalizationTime: .invalid
        ))
        #expect(broad == [.partial("alpha beta")])

        // Narrower tail inside the enclosing range must not erase the broader hypothesis.
        let narrowed = accumulator.consume(.init(
            segments: [.init(text: "beta", range: Self.range(1.0, 1.0))],
            finalizationTime: .invalid
        ))
        #expect(narrowed == [.partial("alpha beta")])

        // Empty text clears the overlapping pending range and emits an empty partial once.
        let cleared = accumulator.consume(.init(
            segments: [.init(text: "", range: Self.range(0.0, 2.0))],
            finalizationTime: .invalid
        ))
        #expect(cleared == [.partial("")])

        let stillEmpty = accumulator.finish()
        #expect(stillEmpty.isEmpty)
    }
}
