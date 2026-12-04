import CoreGraphics
import Foundation

/// One transition sampled every display frame (DEBUG probe, `-cmux-frame-probe`): where each marked
/// view was on screen at each frame, and how long each frame took. `FrameTraceReport` reads it for
/// the frames where something jumped, popped in, swapped or stalled.
struct FrameTrace: Codable, Equatable, Sendable {
    /// One marked view at one frame: its rect in the window (from the presentation layers, so what
    /// was drawn), its opacity, and which view instance it was (a swap changes `instance`).
    struct Mark: Codable, Equatable, Sendable {
        var x: Double, y: Double, w: Double, h: Double
        var alpha: Double
        var instance: Int
    }

    struct Frame: Codable, Equatable, Sendable {
        /// From the start of the trace to this frame's display link callback, ms.
        var t: Double
        /// Since the previous frame, ms.
        var dt: Double
        var marks: [String: Mark]
    }

    var label: String
    /// The display's frame interval, ms (8.33 at 120 Hz).
    var frameMs: Double
    var frames: [Frame] = []
    /// Main-thread time spent busy (run loop not waiting) over the trace, ms.
    var mainBusyMs: Double = 0
    /// Named moments (the pick, the tab active, the backend's tab binding), ms from the start.
    var events: [String: Double] = [:]

    /// One frame's marks from every marked view sampled in it (name, mark). Content markers
    /// (`terminal.`) are named by the page whose rect holds most of them (`terminal.surface@page.X`)
    /// before two views of one name are told apart, so two tabs' terminals on screen at once (the
    /// tab left and the tab arriving) are both kept. Two views under one final name: the one drawn
    /// more strongly is the one seen.
    static func marks(_ sampled: [(name: String, mark: Mark)]) -> [String: Mark] {
        var marks: [String: Mark] = [:]
        func keep(_ name: String, _ mark: Mark) {
            if let other = marks[name], other.alpha >= mark.alpha { return }
            marks[name] = mark
        }
        for (name, mark) in sampled where !name.hasPrefix("terminal.") { keep(name, mark) }
        let pages = marks.filter { $0.key.hasPrefix("page.") }
        for (name, mark) in sampled where name.hasPrefix("terminal.") {
            let page = pages.max { overlap($0.value, mark) < overlap($1.value, mark) }
            let owner = page.map { overlap($0.value, mark) > 0 ? $0.key : "none" } ?? "none"
            keep("\(name)@\(owner)", mark)
        }
        return marks
    }

    static func overlap(_ a: Mark, _ b: Mark) -> Double {
        let w = min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
        let h = min(a.y + a.h, b.y + b.h) - max(a.y, b.y)
        return w > 0 && h > 0 ? w * h : 0
    }
}

/// What a trace shows, per marker family: every frame where a view moved a way it must not.
struct FrameTraceReport: Codable, Equatable, Sendable {
    struct Problem: Codable, Equatable, Sendable {
        var frame: Int
        var t: Double
        var marker: String
        /// `jump` (moved more than the threshold vertically or in size), `reverse` (horizontal motion
        /// changed direction), `twice` (moved again after it had settled), `swap` (another view
        /// instance took its place), `pop` (appeared or vanished without fading), `empty` (no page
        /// content drawn where the page is), `hitch` (a frame took more than 1.5 intervals).
        var kind: String
        var amount: Double
    }

    var label: String
    var frames: Int
    var durationMs: Double
    var frameMs: Double
    var hitches: Int
    /// Time over the frame budget summed across hitched frames, ms, and per second of trace.
    var hitchMs: Double
    var hitchRatio: Double
    var mainBusyMs: Double
    var problems: [Problem]
    var events: [String: Double]

    /// `pageMarkers`: the page families (`page.`, `terminal.`): they must move only horizontally, in
    /// one direction, once. `threshold`: points a view may move per frame vertically or in size.
    static func make(_ trace: FrameTrace, threshold: Double = 0.5,
                     pagePrefixes: [String] = ["page.", "terminal.", "accessory."]) -> FrameTraceReport {
        var problems: [Problem] = []
        let budget = trace.frameMs * 1.5
        var hitches = 0
        var hitchMs = 0.0
        for (i, f) in trace.frames.enumerated() where i > 0 && f.dt > budget {
            hitches += 1
            hitchMs += f.dt - trace.frameMs
            problems.append(Problem(frame: i, t: f.t, marker: "display", kind: "hitch", amount: f.dt))
        }
        let names = Set(trace.frames.flatMap { $0.marks.keys }).sorted()
        for name in names where pagePrefixes.contains(where: { name.hasPrefix($0) }) {
            var previous: FrameTrace.Mark?
            var direction = 0.0
            var settledAt: Int?
            let held = heldName(over: name)
            for (i, f) in trace.frames.enumerated() {
                let mark = f.marks[name]
                defer { previous = mark }
                // A page held over its replacement (`terminal.held@page.X`, the placeholder's page a
                // takeover keeps on top until the live page draws): what changes under it is not seen.
                if let held, i > 0, covers(f.marks[held]) || covers(trace.frames[i - 1].marks[held]) { continue }
                guard let mark else {
                    // Vanishing where it was seen: a page-wide view whose rect still overlapped the
                    // screen (a page beside the screen, one page width or more away, is not seen).
                    if let previous, previous.alpha > 0.05, abs(previous.x) < previous.w - 0.5 {
                        problems.append(Problem(frame: i, t: f.t, marker: name, kind: "pop", amount: previous.alpha))
                    }
                    continue
                }
                guard let p = previous else {
                    // Appearing at full opacity inside the screen (not sliding in from an edge). A held
                    // page's marker is the page already on screen under its new name, not a new view.
                    if i > 0, mark.alpha > 0.95, mark.x > -1, mark.x < 1, !name.hasPrefix(Self.heldPrefix) {
                        problems.append(Problem(frame: i, t: f.t, marker: name, kind: "pop", amount: mark.alpha))
                    }
                    continue
                }
                if mark.instance != p.instance {
                    problems.append(Problem(frame: i, t: f.t, marker: name, kind: "swap", amount: 0))
                }
                let dy = abs(mark.y - p.y), dh = abs(mark.h - p.h), dw = abs(mark.w - p.w)
                let vertical = max(dy, dh, dw)
                if vertical > threshold {
                    problems.append(Problem(frame: i, t: f.t, marker: name, kind: "jump", amount: vertical))
                }
                let dx = mark.x - p.x
                if abs(dx) > threshold {
                    if let settled = settledAt, i - settled > 2 {
                        problems.append(Problem(frame: i, t: f.t, marker: name, kind: "twice", amount: dx))
                    }
                    if direction != 0, dx.sign != direction.sign, abs(dx) > 1 {
                        problems.append(Problem(frame: i, t: f.t, marker: name, kind: "reverse", amount: dx))
                    }
                    direction = dx
                    settledAt = nil
                } else if direction != 0, settledAt == nil {
                    settledAt = i
                }
                if p.alpha > 0.95, mark.alpha < 0.05 || (p.alpha < 0.05 && mark.alpha > 0.95) {
                    problems.append(Problem(frame: i, t: f.t, marker: name, kind: "pop", amount: mark.alpha - p.alpha))
                }
            }
        }
        // A page on screen with nothing drawn in it: after a page's content (`terminal.*@page.X`)
        // first showed, a frame where page X is on screen and none of its content is drawn.
        let owners = Set(names.compactMap { name -> String? in
            guard name.hasPrefix("terminal."), let at = name.firstIndex(of: "@") else { return nil }
            return String(name[name.index(after: at)...])
        }).filter { $0.hasPrefix("page.") }.sorted()
        for page in owners {
            let content = names.filter { $0.hasPrefix("terminal.") && $0.hasSuffix("@" + page) }
            let drawn = { (f: FrameTrace.Frame) in
                content.contains { name in f.marks[name].map { $0.alpha > 0.5 && $0.w > 1 && $0.h > 1 } ?? false }
            }
            guard let first = trace.frames.firstIndex(where: drawn) else { continue }
            for (i, f) in trace.frames.enumerated() where i > first {
                guard let p = f.marks[page], abs(p.x) < p.w * 0.5 else { continue }
                if !drawn(f) { problems.append(Problem(frame: i, t: f.t, marker: page, kind: "empty", amount: 0)) }
            }
        }
        let duration = trace.frames.last?.t ?? 0
        return FrameTraceReport(label: trace.label, frames: trace.frames.count, durationMs: duration, frameMs: trace.frameMs,
                                hitches: hitches, hitchMs: hitchMs, hitchRatio: duration > 0 ? hitchMs / (duration / 1000) : 0,
                                mainBusyMs: trace.mainBusyMs, problems: problems, events: trace.events)
    }

    /// The markers of a page held over its replacement (`TerminalTabPage`'s `heldOver`): its
    /// terminal (`terminal.held@page.X`) and its cover (`terminal.heldcover@page.X`).
    static let heldPrefix = "terminal.held"

    /// The held page's terminal marker over a page's content marker (`terminal.surface@page.X` ->
    /// `terminal.held@page.X`); nil for the held page's own markers and for markers of no page.
    static func heldName(over name: String) -> String? {
        guard name.hasPrefix("terminal."), !name.hasPrefix(heldPrefix), let at = name.firstIndex(of: "@") else { return nil }
        return "terminal.held@" + name[name.index(after: at)...]
    }

    /// A held page drawn opaque enough that nothing under it is seen.
    static func covers(_ mark: FrameTrace.Mark?) -> Bool { (mark?.alpha ?? 0) > 0.95 }
}
