import Foundation

/// One bench result, the same shape on both platforms and both renderers, printed as one `LISTBENCH {json}` line
/// (and appended to the results file) so the report folds the old view and the Metal view side by side.
public struct ListBenchRecord: Codable, Equatable, Sendable {
    /// `mac` or `ios`.
    public var platform: String
    /// `old` (today's view) or `metal`.
    public var renderer: String
    /// `n50`, `n500`, `n5000`, `empty`.
    public var fixture: String
    /// `light` or `dark`.
    public var appearance: String
    /// `open`, `fling`, `stream`, `collapse`, `drag`, `pin`, `insert-remove`, `idle`.
    public var phase: String
    /// Host: model, OS, display refresh (Hz), and for a shared fleet Mac its load before the run.
    public var host: [String: String] = [:]

    /// Time to first frame with rows on screen, ms (`open` only).
    public var ttffMs: Double?
    /// Frame intervals as presented (else between display-link ticks that drew), ms.
    public var frames: Int?
    public var p50: Double?, p95: Double?, p99: Double?, max: Double?
    /// Intervals past 8.83 ms (one 120 Hz frame missed) and past 17.2 ms.
    public var over8ms: Int?, over16ms: Int?
    /// Frames presented later than 1.5 refresh intervals after the one before, and hitch time per second of motion.
    public var hitches: Int?
    public var hitchRatioMsPerS: Double?
    /// The main thread's own CPU per frame, ms: what a 120 Hz screen must fit in 8.33 ms.
    public var mainCpuP50: Double?, mainCpuP95: Double?, mainCpuP99: Double?, mainCpuMax: Double?
    /// Frames where a part of the list's viewport showed no row content (a row slot with no drawn row).
    public var blankFrames: Int?
    /// Process footprint after the phase settles, MB.
    public var memMB: Double?
    /// Free-form counters (rows configured, laid out, quads, atlas pages, sync layouts…).
    public var counters: [String: Double] = [:]

    public init(platform: String, renderer: String, fixture: String, appearance: String, phase: String) {
        (self.platform, self.renderer, self.fixture, self.appearance, self.phase) = (platform, renderer, fixture, appearance, phase)
    }

    /// `LISTBENCH {json}`: one line, sorted keys.
    public var line: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return "LISTBENCH " + json
    }
}
