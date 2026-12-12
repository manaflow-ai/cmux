import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// A held New Tab key makes a tab every 30 to 80 ms; the open's tween is 200 ms. Every key gave every tab a new target,
/// so the whole strip moved on every key and never rested, each new tab came in at no width on the last tab's edge
/// (a few letters of its title), and a strip that scrolls slid on every key.
///
/// The first new tab opens the Chrome way; a tab that comes while that open still moves is at its slot at once, whole
/// and selected, and every move in flight ends at its target in the same frame (`TabOpenBurst`). A new tab after the
/// strip came to rest opens the Chrome way again.
///
/// The seam is `TabStripBurstTests.Run` (the strip in the app's pane content in no window); time between two keys
/// passes by making every animation older (`TabCloseLikeChromeTests.age`).
@MainActor @Suite(.serialized) struct HeldNewTabLandsAtOnceTests {
    /// What every tab shows now against its model frame, and the problems: a move still in flight, a tab not at its
    /// frame, one wider than the widest a tab may be.
    static func problems(_ strip: TabStripView, after name: String) -> [String] {
        let now = CACurrentMediaTime()
        var problems: [String] = []
        let keys = TabCloseMotionTests.moveKeys(strip)
        if !keys.isEmpty { problems.append("\(name): \(keys.count) strip moves still on the tabs (\(keys.prefix(4)))") }
        for (id, cell) in strip.cells {
            let shown = TabCloseMotionTests.shown(cell, at: now)
            let frame = cell.layer.frame
            if abs(shown.x - frame.minX) > 0.5 || abs(shown.width - frame.width) > 0.5 {
                problems.append("\(name): \(id.rawValue) shows \(shown.x)+\(shown.width), its frame is \(frame.minX)+\(frame.width)")
            }
            if shown.width > strip.metrics.maxTabWidth + 0.5 {
                problems.append("\(name): \(id.rawValue) is \(shown.width) pt wide, the widest is \(strip.metrics.maxTabWidth)")
            }
        }
        return problems
    }

    enum Strip: String, CaseIterable, CustomTestStringConvertible {
        /// Tabs at their widest: a new tab takes room from none until the row is shared.
        case roomy
        /// The row is shared: every new tab narrows every tab.
        case shared
        /// The strip already scrolls: a new tab is past its end.
        case scrolls

        var tabs: Int {
            switch self {
            case .roomy: 1
            case .shared: 4
            case .scrolls: 40
            }
        }

        var testDescription: String { rawValue }
    }

    /// Keys 66 ms apart (a held key): from the second on, each new tab is whole at its slot and nothing moves.
    @Test(arguments: Strip.allCases)
    func aHeldKeyLandsEachNewTabAtOnce(_ which: Strip) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            var run = TabStripBurstTests.Run(tabs: which.tabs)
            if which == .scrolls { try #require(run.strip.result.isOverflowing, "SETUP: \(which.tabs) tabs do not overflow the strip") }
            run.open()
            try #require(!TabCloseMotionTests.moveKeys(run.strip).isEmpty, "SETUP: the first new tab did not open on a move")
            var problems: [String] = []
            for key in 2...5 {
                TabCloseLikeChromeTests.age(run.strip, by: 0.066)
                run.open()
                problems += Self.problems(run.strip, after: "key \(key)")
                let newest = try #require(run.strip.cells[TabID("new\(run.made)")], "SETUP: no cell for the newest tab")
                let slot = try #require(run.strip.result.slot(newest.item.id), "SETUP: no slot for the newest tab")
                if abs(newest.layer.frame.width - (slot.width * 2).rounded() / 2) > 0.5 {
                    problems.append("key \(key): the new tab is \(newest.layer.frame.width) pt wide, its slot \(slot.width)")
                }
                // It shows whole inside the strip's clip.
                let clip = run.strip.scrollingLayer.bounds
                if newest.layer.frame.minX < clip.minX - 0.5 || newest.layer.frame.maxX > clip.maxX + 0.5 {
                    problems.append("key \(key): the new tab at \(newest.layer.frame) is not whole inside the clip \(clip)")
                }
            }
            #expect(problems.isEmpty, Comment(rawValue: problems.prefix(14).joined(separator: "\n")))
        }
    }

    /// A new tab after the strip came to rest opens the Chrome way, on a move.
    @Test func aNewTabAfterRestStillOpensOnAMove() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            var run = TabStripBurstTests.Run(tabs: 3)
            run.open()
            try #require(!TabCloseMotionTests.moveKeys(run.strip).isEmpty, "SETUP: the first new tab did not open on a move")
            TabCloseLikeChromeTests.age(run.strip, by: Motion.tabs.duration(MotionTween.tabOpen, in: nil) + 0.1)
            run.open()
            let newest = try #require(run.strip.cells[TabID("new2")])
            let now = CACurrentMediaTime()
            #expect(TabCloseMotionTests.shown(newest, at: now).width < newest.layer.frame.width - 1,
                    "a new tab after rest opens from no width, as before")
        }
    }
}
