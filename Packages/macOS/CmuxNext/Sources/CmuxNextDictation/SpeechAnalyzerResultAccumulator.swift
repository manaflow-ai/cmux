import CoreMedia

/// Folds SpeechAnalyzer result ranges into replaceable partials and committed finals.
///
/// Speech modules may advance ``Snapshot/finalizationTime`` without publishing a
/// second result marked final. Keeping the audio ranges here lets the adapter
/// commit those older hypotheses before the next volatile phrase replaces them.
struct SpeechAnalyzerResultAccumulator: Sendable {
    private static let committedSegmentLimit = 128

    /// A transcription fragment and the source-audio range it describes.
    struct Segment: Sendable, Equatable {
        let text: String
        let range: CMTimeRange
    }

    /// The range-aware metadata copied from one SpeechTranscriber result.
    struct Snapshot: Sendable {
        let segments: [Segment]
        let finalizationTime: CMTime
    }

    private var pendingSegments: [Segment] = []
    private var finalizationTime: CMTime?
    private var transcript = DictationTranscript()
    private var committedSegments: [Segment] = []
    private var hasPublishedVolatileText = false

    /// Consumes one result and returns the events that are safe to expose.
    mutating func consume(_ snapshot: Snapshot) -> [DictationTranscriptionEvent] {
        for segment in snapshot.segments {
            replaceOverlappingSegment(segment)
        }

        guard snapshot.finalizationTime.isValid else {
            return emitVolatileEvent()
        }
        if let finalizationTime {
            if CMTimeCompare(snapshot.finalizationTime, finalizationTime) > 0 {
                self.finalizationTime = snapshot.finalizationTime
            }
        } else {
            finalizationTime = snapshot.finalizationTime
        }

        return emitReadyEvents()
    }

    /// Flushes every remaining fragment when the module result stream ends.
    mutating func finish() -> [DictationTranscriptionEvent] {
        let ready = pendingSegments
        pendingSegments.removeAll(keepingCapacity: false)
        var events: [DictationTranscriptionEvent] = []
        for segment in ready {
            if let event = finalEvent(for: segment) {
                events.append(event)
            }
        }
        if hasPublishedVolatileText {
            if events.isEmpty {
                events.append(.partial(""))
            }
            hasPublishedVolatileText = false
        }
        return events
    }

    private mutating func emitReadyEvents() -> [DictationTranscriptionEvent] {
        guard let finalizationTime else {
            return emitVolatileEvent()
        }
        guard pendingSegments.contains(where: { CMTimeCompare($0.range.end, finalizationTime) <= 0 }) else {
            return emitVolatileEvent(clearWhenEmpty: true)
        }

        var ready: [Segment] = []
        var remaining: [Segment] = []
        remaining.reserveCapacity(pendingSegments.count)
        for segment in pendingSegments {
            if CMTimeCompare(segment.range.end, finalizationTime) <= 0 {
                ready.append(segment)
            } else {
                remaining.append(segment)
            }
        }
        pendingSegments = remaining
        var events: [DictationTranscriptionEvent] = []
        for segment in ready {
            if let event = finalEvent(for: segment) {
                events.append(event)
            }
        }
        events.append(contentsOf: emitVolatileEvent(clearWhenEmpty: events.isEmpty))
        return events
    }

    private mutating func replaceOverlappingSegment(_ segment: Segment) {
        guard segment.range.isValid else { return }
        if segment.text.isEmpty {
            pendingSegments.removeAll { existing in
                Self.rangesOverlap(existing.range, segment.range)
            }
            return
        }
        // A later result can narrow its range to the still-volatile tail.
        // Keep the older enclosing segment so finalized text outside that
        // tail is not erased before its boundary is emitted.
        if pendingSegments.contains(where: { existing in
            Self.rangesOverlap(existing.range, segment.range)
                && Self.rangeContains(existing.range, segment.range)
                && existing.range != segment.range
        }) {
            return
        }
        pendingSegments.removeAll { existing in
            Self.rangesOverlap(existing.range, segment.range)
        }
        Self.insertSorted(segment, into: &pendingSegments)
    }

    private mutating func emitVolatileEvent(
        clearWhenEmpty: Bool = true
    ) -> [DictationTranscriptionEvent] {
        var text = ""
        for segment in pendingSegments {
            text += uncommittedText(for: segment)
        }
        guard !text.isEmpty else {
            guard clearWhenEmpty, hasPublishedVolatileText else { return [] }
            hasPublishedVolatileText = false
            return [.partial("")]
        }
        hasPublishedVolatileText = true
        _ = transcript.apply(.partial(text))
        return [.partial(text)]
    }

    private mutating func finalEvent(for segment: Segment) -> DictationTranscriptionEvent? {
        let text = uncommittedText(for: segment)
        guard !text.isEmpty else { return nil }
        let event = transcript.apply(.final(text)).map(DictationTranscriptionEvent.final)
        rememberCommittedSegment(segment)
        return event
    }

    /// Removes only text whose audio range overlaps an already committed range.
    /// A repeated phrase in a later, disjoint range therefore remains intact.
    private func uncommittedText(for segment: Segment) -> String {
        var hasOverlap = false
        var joined = ""
        var spaced = ""
        for existing in committedSegments where Self.rangesOverlap(existing.range, segment.range) {
            if hasOverlap { spaced += " " }
            hasOverlap = true
            joined += existing.text
            spaced += existing.text
        }
        guard hasOverlap else { return segment.text }

        if !joined.isEmpty, segment.text.hasPrefix(joined) {
            return String(segment.text.dropFirst(joined.count))
        }
        if spaced != joined, !spaced.isEmpty, segment.text.hasPrefix(spaced) {
            return String(segment.text.dropFirst(spaced.count))
        }
        // An exact/contained range or an overlapping revision without a safe
        // textual prefix is suppressed to avoid duplicating committed audio.
        return ""
    }

    private mutating func rememberCommittedSegment(_ segment: Segment) {
        committedSegments.removeAll { existing in
            Self.rangesOverlap(existing.range, segment.range)
                || Self.rangeContains(segment.range, existing.range)
        }
        Self.insertSorted(segment, into: &committedSegments)
        if committedSegments.count > Self.committedSegmentLimit {
            committedSegments.removeFirst(committedSegments.count - Self.committedSegmentLimit)
        }
    }

    private static func insertSorted(_ segment: Segment, into segments: inout [Segment]) {
        if let last = segments.last, !segmentPrecedes(segment, last) {
            segments.append(segment)
            return
        }
        if let index = segments.firstIndex(where: { segmentPrecedes(segment, $0) }) {
            segments.insert(segment, at: index)
        } else {
            segments.append(segment)
        }
    }

    private static func rangesOverlap(_ lhs: CMTimeRange, _ rhs: CMTimeRange) -> Bool {
        CMTimeCompare(lhs.start, rhs.end) < 0
            && CMTimeCompare(rhs.start, lhs.end) < 0
    }

    private static func rangeContains(_ outer: CMTimeRange, _ inner: CMTimeRange) -> Bool {
        CMTimeCompare(outer.start, inner.start) <= 0
            && CMTimeCompare(outer.end, inner.end) >= 0
    }

    private static func segmentPrecedes(_ lhs: Segment, _ rhs: Segment) -> Bool {
        let startOrder = CMTimeCompare(lhs.range.start, rhs.range.start)
        if startOrder != 0 { return startOrder < 0 }
        return CMTimeCompare(lhs.range.end, rhs.range.end) < 0
    }
}
