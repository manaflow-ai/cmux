import CmuxNextDesignTokens
/// The key window changes of the cmux windows during a ``SwitchFrameTimer`` recording, counted per switch.
///
/// A Chromium page has its own child window, and it gets the keys only while that window is key. A switch between
/// two workspaces that each show a page moves the key window twice: the page that left gives it to the cmux window
/// (its window is ordered out), then the page that shows takes it after its first frame. Each change makes AppKit
/// tell every control of the cmux window. Chromium has all tabs in one window and changes no key window on a tab
/// switch, so the count per switch is the measure.
///
/// The marks are the bench spans `key.become` and `key.resign` (the cmux window's `becomeKey` and `resignKey`), the
/// ones `debug.new_tab`'s `bench_create` counts. A switch owns the marks from its intent to the next switch's
/// intent: the second change comes after the switch's own commit.
///
/// The counting is cmux-design-core's `window.switchKeyChanges` (`src/window/diagnostics.rs`).
public nonisolated struct SwitchKeyChanges: Equatable, Sendable, Codable {
    /// One mark: a cmux window became key or resigned key.
    public nonisolated struct Mark: Equatable, Sendable, Codable {
        public var became: Bool
        /// Milliseconds since the recording started.
        public var at: Double

        public init(became: Bool, at: Double) {
            (self.became, self.at) = (became, at)
        }
    }

    public var marks: [Mark]
    /// The ring that recorded the marks filled: later marks are missing, so a count may be short.
    public var full: Bool

    public init(marks: [Mark], full: Bool = false) {
        (self.marks, self.full) = (marks, full)
    }

    /// The marks among a bench's spans (each: its name and its start in ms since the recording started, as the
    /// rows' `at_ms`); `full` when the spans filled their ring of `capacity`.
    public init(spans: [(name: String, start: Double)], capacity: Int) {
        let request = Request(spans: spans.map { Request.Span(name: $0.name, start: $0.start) }, capacity: max(0, capacity))
        self = Self.ask(request).changes
    }

    /// The count columns of each row, given each row's `at_ms` in the rows' order (nil: a row with no place gets
    /// no column). A row owns the marks from its `at_ms` up to the next placed row's `at_ms`; the last row owns the
    /// rest, and a mark before the first row is no row's. `key_changes` is `key_become` plus `key_resign`;
    /// `key_marks_full` is 1 when ``full``.
    public func columns(forRowsAt starts: [Double?]) -> [[String: Double]] {
        Self.ask(Request(changes: self, starts: starts)).columns ?? []
    }

    /// `rows` with the count columns of each row that has `at_ms`; a row's own column of the same name stays.
    public func counted(_ rows: [[String: Double]]) -> [[String: Double]] {
        Self.ask(Request(changes: self, rows: rows)).counted ?? rows
    }

    private static func ask(_ request: Request) -> Reply {
        let unchanged = Reply(changes: request.changes ?? SwitchKeyChanges(marks: []), columns: nil, counted: nil)
        return DesignCore().value("window.switchKeyChanges", request, else: unchanged)
    }

    /// `window.switchKeyChanges`'s wire shapes.
    private nonisolated struct Request: Encodable, Sendable {
        nonisolated struct Span: Encodable, Sendable {
            var name: String
            var start: Double
        }

        var changes: SwitchKeyChanges?
        var spans: [Span]?
        var capacity: Int?
        var starts: [Double?]?
        var rows: [[String: Double]]?

        init(changes: SwitchKeyChanges? = nil, spans: [Span]? = nil, capacity: Int? = nil, starts: [Double?]? = nil,
             rows: [[String: Double]]? = nil) {
            (self.changes, self.spans, self.capacity, self.starts, self.rows) = (changes, spans, capacity, starts, rows)
        }
    }

    private nonisolated struct Reply: Decodable, Sendable {
        var changes: SwitchKeyChanges
        var columns: [[String: Double]]?
        var counted: [[String: Double]]?
    }
}
