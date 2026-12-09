import AppKit
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// A new tab appears once, at its final width: no shrink, no overshoot, nothing over its neighbour (Leo 2026-12-09, in short:
/// sometimes a new tab opens with a 4-part animation; slow his clip down, see every frame in between, redline it). His clip, a sixth tab opened right after the selected third on a loaded
/// Mac: the tab at its final place, then shrunk with its label cut to "Ne", then past its slot over the next tab's
/// label, then back. These sample a new tab's move as the render server shows it (`TabStripMove.shownFrame`), at 11
/// points, through what a loaded Mac does to it: the commit that first shows the open comes late (the move clock starts
/// the open there, `TabMoveClock`), and the daemon's tab takes the stand-in's cell 40 ms later (`TabCellHandOver`), its
/// title arriving then or not.
@MainActor @Suite(.serialized, .closesItsWindows) struct TabStripNewTabOnceTests {
    @MainActor final class Harness {
        let model: TabStripModel
        let strip: TabStripView
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)

        init() {
            model = TabStripModel(tabs: (0..<5).map { TabItem(id: TabID("t\($0)"), title: $0 == 0 ? "Hello and welcome" : "New Tab") },
                                  selectedID: TabID("t2"))
            strip = TabStripView(model: model)
            strip.dragsWindowFromEmptySpace = false
            strip.frame = NSRect(x: 0, y: 0, width: 1000, height: TabStripView.preferredHeight)
            window.contentView = strip
            window.orderFrontRegardless()
            strip.layoutSubtreeIfNeeded()
            model.intentHandler = { [unowned self] intent in if case .select(let id) = intent { self.model.selectedID = id } }
        }

        /// What `id`'s cell shows at media time `time`, in the clip's coordinates.
        func shown(_ id: String, at time: CFTimeInterval) -> CGRect? {
            strip.cells[TabID(id)].map { TabStripMove.shownFrame($0.layer, at: time) }
        }

        /// Every cell's shown frame at `time`, left to right.
        func row(at time: CFTimeInterval) -> [(id: String, frame: CGRect)] {
            strip.cells.map { ($0.key.rawValue, TabStripMove.shownFrame($0.value.layer, at: time)) }.filter { $0.1.width > 0.5 }.sorted { $0.1.minX < $1.1.minX }
        }
    }

    /// Eleven times from `start` over `span` seconds.
    static func samples(from start: CFTimeInterval, over span: CFTimeInterval) -> [CFTimeInterval] {
        (0...10).map { start + span * Double($0) / 10 }
    }

    /// Opens `p` after the selected `t2`, its commit `late` seconds after the sync; then, `handOver` seconds later, the daemon's
    /// tab `r` takes its cell (titled `title`). Returns the times the open and the hand-over began.
    func open(_ h: Harness, late: CFTimeInterval, handOver: CFTimeInterval, title: String) async throws -> (CFTimeInterval, CFTimeInterval) {
        var tabs = h.model.tabs
        tabs.insert(TabItem(id: TabID("p"), title: "New Tab"), at: 3)
        h.model.tabs = tabs
        h.model.selectedID = TabID("p")
        let opened = CACurrentMediaTime()
        h.strip.syncFromModel()
        // The commit that first shows it comes `late` (a busy main thread): the clock starts the open there.
        h.strip.moveClock.commit(in: h.strip, at: opened + late)
        try await Task.sleep(for: .milliseconds(Int(handOver * 1000)))
        h.model.successors[TabID("r")] = TabID("p")
        h.model.tabs = h.model.tabs.map { $0.id == TabID("p") ? TabItem(id: TabID("r"), title: title) : $0 }
        h.model.selectedID = TabID("r")
        let handed = CACurrentMediaTime()
        h.strip.syncFromModel()
        return (opened, handed)
    }

    @Test(arguments: [(0.0, "New Tab"), (0.07, "New Tab"), (0.07, ""), (0.12, "New Tab")])
    func aNewTabGrowsOnceToItsSlotAndNeverPastIt(_ late: CFTimeInterval, _ title: String) async throws {
        let h = Harness()
        defer { h.window.closeAfterTest() }
        let (opened, _) = try await open(h, late: late, handOver: 0.04, title: title)
        let id = h.strip.cells[TabID("r")] != nil ? "r" : "p"
        let final = try #require(h.strip.cells[TabID(id)]?.frame, "the new tab has no cell")
        // From the open to well past its end: the frames the person sees.
        let times = Self.samples(from: opened, over: 0.45 + late)
        let frames = times.compactMap { h.shown(id, at: $0) }
        let trace = frames.map { "x \(Int($0.minX)) w \(Int($0.width))" }.joined(separator: ", ")
        // One approach: the width only grows toward its final width, the left edge only moves toward its final place.
        for (a, b) in zip(frames, frames.dropFirst()) {
            #expect(b.width >= a.width - 0.5, "the new tab shrank on its way in: \(trace)")
            #expect(abs(b.minX - final.minX) <= abs(a.minX - final.minX) + 0.5, "the new tab moved away from its slot: \(trace)")
        }
        #expect(frames.allSatisfy { $0.width <= final.width + 0.5 }, "the new tab grew past its width: \(trace)")
        // Shown at its final place early and then sent back (the clip's first two phases).
        if let firstFinal = frames.firstIndex(where: { abs($0.minX - final.minX) < 0.5 && abs($0.width - final.width) < 0.5 }) {
            #expect(frames[firstFinal...].allSatisfy { abs($0.minX - final.minX) < 0.5 && abs($0.width - final.width) < 0.5 },
                    "the new tab showed at its final frame, then moved again: \(trace)")
        }
        // No two tabs over each other at any sample.
        for time in times {
            let row = h.row(at: time)
            for (a, b) in zip(row, row.dropFirst()) {
                #expect(a.frame.maxX <= b.frame.minX + 0.5,
                        "\(a.id) runs over \(b.id) at +\(Int((time - opened) * 1000)) ms: \(a.frame) \(b.frame); new tab \(trace)")
            }
        }
    }
}
