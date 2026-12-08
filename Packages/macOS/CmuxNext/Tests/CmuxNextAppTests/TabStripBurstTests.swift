import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// Aziz 2026-12-07, of Cmd-T pressed again and again 90 to 150 ms apart: "they see a [+] icon travelling leftwards
/// weirdly ... this is bad and we need to fix". The recording: tabs that were at rest squeezed to a quarter of their
/// width and grown again, icons of one tab over the title of another, an icon alone running left to the first tab.
///
/// What every frame of a burst must show (frame rule 2, no state a person cannot read): a tab is one unit, so its
/// icon and its title are inside it and no tab is over another; the tabs stand edge to edge in their order (the only
/// room between two is a tab's own, opening or closing); a tab that stays is never narrower than it is at rest
/// before and after; and the + is right after the last tab's edge as that edge shows.
///
/// The seam is `TabCloseMotionTests`': the strip in the app's pane content in no window, each 120 Hz tick read from
/// the layers' animations as the render server evaluates them. Time between two presses passes by making every
/// animation that much older (`TabCloseLikeChromeTests.age`), so a press lands on the moves before it part of
/// their way with no wait.
@MainActor @Suite(.serialized) struct TabStripBurstTests {
    /// A strip and what a burst did to it.
    struct Run {
        let rig: TabCloseMotionTests.Rig
        var made = 0
        /// The tabs closed, newest last (Cmd-Shift-T takes the last), each with the index it had.
        var closed: [(item: TabItem, index: Int)] = []
        var problems: [String] = []
        var table: [String] = []
        var tick = 0

        var strip: TabStripView { rig.strip }

        init(tabs count: Int) {
            let items = TabCloseLikeChromeTests.tabs(count)
            rig = TabCloseMotionTests.rig(items, selected: items[count - 1].id)
        }

        /// Cmd-T: a new tab after the last, selected.
        mutating func open() {
            made += 1
            let item = TabItem(id: TabID("new\(made)"), title: "New tab \(made) with a title long enough to clip")
            rig.model.tabs.append(item)
            rig.model.selectedID = item.id
            sync()
        }

        /// Cmd-W: the selected tab closes and the one before it (after it, for the first) is selected.
        mutating func close() throws {
            let selected = rig.model.selectedID
            let found = rig.model.tabs.firstIndex { $0.id == selected }
            let index = try #require(found, "SETUP: no selected tab to close")
            try #require(rig.model.tabs.count > 1, "SETUP: a pane's last tab is no strip close")
            closed.append((rig.model.tabs[index], index))
            rig.model.selectedID = rig.model.tabs[index > 0 ? index - 1 : 1].id
            rig.model.tabs.remove(at: index)
            sync()
        }

        /// Cmd-Shift-T: the tab closed last comes back at its place, selected.
        mutating func reopen() throws {
            try #require(!closed.isEmpty, "SETUP: nothing closed to reopen")
            let last = closed.removeLast()
            rig.model.tabs.insert(last.item, at: min(last.index, rig.model.tabs.count))
            rig.model.selectedID = last.item.id
            sync()
        }

        func sync() {
            strip.sync(fromModel: true)
            rig.pane.layoutSubtreeIfNeeded()
        }

        /// Reads the next `seconds` of what the strip shows, tick by tick, then lets them pass.
        mutating func watch(_ seconds: CFTimeInterval, widthsAtRest: [TabID: (before: CGFloat, after: CGFloat)] = [:]) {
            let cells = Array(strip.cells.values)
            let begin = TabCloseMotionTests.latestMoveBegin(cells) ?? CACurrentMediaTime()
            // The parts' keyframes begin a moment after the move's (`TabCloseLikeChromeTests.firstFrame`).
            let first = cells.map { TabCloseLikeChromeTests.firstFrame($0, moveBegin: begin) }.max() ?? begin
            let plus = strip.newTabButton.layer
            let m = strip.metrics
            for k in 0..<max(1, Int((seconds * 120).rounded(.up))) {
                let time = first + Double(k) / 120
                check(at: time, plus: plus, metrics: m, widthsAtRest: widthsAtRest)
                tick += 1
            }
            TabCloseLikeChromeTests.age(strip, by: seconds)
        }

        private mutating func check(at time: CFTimeInterval, plus: CALayer?, metrics m: TabStripMetrics,
                                    widthsAtRest: [TabID: (before: CGFloat, after: CGFloat)]) {
            let strip = rig.strip
            var shown: [(id: TabID, x: CGFloat, width: CGFloat, cell: TabCell)] = strip.cells.map { id, cell in
                let frame = TabCloseMotionTests.shown(cell, at: time)
                return (id, frame.x, frame.width, cell)
            }
            // A cell at no width shows nothing: its neighbours are each other's.
            shown = shown.filter { $0.width > 0.01 }.sorted { ($0.x, $0.x + $0.width) < ($1.x, $1.x + $1.width) }
            table.append("tick \(tick): " + shown.map { String(format: "%@ %.1f+%.1f", $0.id.rawValue, $0.x, $0.width) }.joined(separator: " | "))
            for (left, right) in zip(shown, shown.dropFirst()) {
                let gap = right.x - (left.x + left.width)
                if abs(gap) > 0.75 { problems.append("tick \(tick): \(right.id.rawValue) starts \(gap) pt from the end of \(left.id.rawValue)") }
            }
            // The order on screen is the strip's: a closing tab keeps its place among the tabs that stay.
            let listed = strip.displayed.map { $0.id }
            let onScreen = shown.map { $0.id }.filter { listed.contains($0) }
            let inOrder = listed.filter { onScreen.contains($0) }
            if onScreen != inOrder {
                let names = onScreen.map { $0.rawValue }
                problems.append("tick \(tick): the tabs show as \(names), not in the strip's order")
            }
            if let plus, !strip.newTabButton.isHidden, let end = shown.map({ $0.x + $0.width }).max() {
                let rest = plus.frame.minX - (strip.displayed.compactMap { strip.cells[$0.id]?.layer.frame.maxX }.max() ?? 0)
                let gap = TabCloseLikeChromeTests.shownX(plus, at: time) - end
                if abs(gap - rest) > 0.75 { problems.append("tick \(tick): the + is \(gap) pt after the last tab, \(rest) at rest") }
            }
            for tab in shown {
                if let rest = widthsAtRest[tab.id], tab.width < min(rest.before, rest.after) - 0.75 {
                    problems.append("tick \(tick): \(tab.id.rawValue) is \(tab.width) pt wide, \(rest.before) before the burst and \(rest.after) after")
                }
                let frame = TabCloseLikeChromeTests.frame(tab.cell, tick: tick, at: time)
                let form = tab.cell.visibility
                let titleX = m.contentLeadingInset + m.iconSize + m.iconTitleSpacing
                guard form.showsIcon, form.showsTitle, tab.width > titleX + 20 else { continue }
                if frame.iconOpacity < 0.999 { problems.append("tick \(tick): \(tab.id.rawValue), \(tab.width) pt wide, hides its icon") }
                if frame.titleOpacity < 0.999 || frame.titleEnd - frame.titleX < 1 {
                    problems.append("tick \(tick): \(tab.id.rawValue), \(tab.width) pt wide, hides its title")
                }
            }
        }

        func report(_ name: String) -> Comment {
            let lines = TabCloseLikeChromeTests.report(problems, limit: 14, heading: "every tick (tab x+width):", table: table)
            return Comment(rawValue: "\(name): \(problems.count) problems\n" + lines)
        }
    }

    enum Burst: String, CaseIterable, CustomTestStringConvertible {
        case open2, open3, open4, open5, open6
        case close2, close3, close4, close5, close6
        /// Cmd-T, Cmd-T, Cmd-W, Cmd-T, Cmd-W, Cmd-W: a tab closed while it opens, one opened while another closes.
        case mixed
        /// Cmd-W three times, then Cmd-Shift-T three times, each over the one before.
        case closeThenReopen
        /// Cmd-T four times in a strip that already scrolls.
        case overflow

        var testDescription: String { rawValue }

        /// The tabs it starts with and its presses (t Cmd-T, w Cmd-W, r Cmd-Shift-T).
        var plan: (tabs: Int, presses: String) {
            switch self {
            case .open2: (2, "tt")
            case .open3: (2, "ttt")
            case .open4: (2, "tttt")
            case .open5: (2, "ttttt")
            case .open6: (2, "tttttt")
            case .close2: (9, "ww")
            case .close3: (9, "www")
            case .close4: (9, "wwww")
            case .close5: (9, "wwwww")
            case .close6: (9, "wwwwww")
            case .mixed: (4, "ttwtww")
            case .closeThenReopen: (9, "wwwrrr")
            case .overflow: (40, "tttt")
            }
        }
    }

    /// Two to six presses, each over the moves of the ones before, at the gaps of the report (90 and 150 ms) and at
    /// a key repeat's (35 ms): every tick of the burst shows a strip a person can read.
    @Test(arguments: Burst.allCases, [0.035, 0.09, 0.15])
    func everyFrameOfABurstIsAStripInOrder(_ which: Burst, gap: CFTimeInterval) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let plan = which.plan
            var run = Run(tabs: plan.tabs)
            try #require(TabCloseMotionTests.moveKeys(run.strip).isEmpty, "SETUP: a strip move runs before the burst")
            if which == .overflow { try #require(run.strip.result.isOverflowing, "SETUP: \(plan.tabs) tabs do not overflow the strip") }
            let before = run.strip.cells.mapValues { $0.layer.bounds.width }
            // A burst of one kind only narrows or only widens a tab that stays; a mixed one may pass a narrower strip.
            let oneKind = Set(plan.presses).count == 1
            var presses = Array(plan.presses)
            var rests: [TabID: (before: CGFloat, after: CGFloat)] = [:]
            if oneKind {
                // Where the burst ends: the same presses on a second strip with no motion.
                var still = Run(tabs: plan.tabs)
                Motion.reduceMotionOverride = true
                for press in presses { try Self.press(press, on: &still) }
                Motion.reduceMotionOverride = false
                for (id, cell) in still.strip.cells { if let was = before[id] { rests[id] = (was, cell.layer.bounds.width) } }
            }
            while !presses.isEmpty {
                try Self.press(presses.removeFirst(), on: &run)
                run.watch(presses.isEmpty ? Motion.tabs.duration(MotionTween.tabOpen, in: nil) + 2.0 / 120 : gap, widthsAtRest: rests)
            }
            #expect(run.problems.isEmpty, run.report("\(which.rawValue) at \(Int(gap * 1000)) ms"))
        }
    }

    static func press(_ press: Character, on run: inout Run) throws {
        switch press {
        case "t": run.open()
        case "w": try run.close()
        default: try run.reopen()
        }
    }

    /// The daemon's tabs take their stand-ins' cells while those still open (`TabStripModel.successors`: Cmd-T shows
    /// a stand-in at once and the store swaps it for its tab a moment later, here two in one snapshot): no tab jumps
    /// in the swap's frame, none closes or opens for it, and the strip moves on to the same places.
    @Test(arguments: [1, 2, 3])
    func standInsReplacedWhileTheyOpenKeepTheirCellsPlaces(_ count: Int) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            var run = Run(tabs: 2)
            for _ in 0..<count {
                run.open()
                run.watch(0.09)
            }
            let strip = run.strip
            let standIns = run.rig.model.tabs.suffix(count)
            let now = CACurrentMediaTime()
            let cellsBefore = try standIns.map { item in try #require(strip.cells[item.id], "SETUP: stand-in \(item.id.rawValue) has no cell") }
            let shownBefore = cellsBefore.map { TabCloseMotionTests.shown($0, at: now) }
            let others = try run.rig.model.tabs.dropLast(count).map { item in (item.id, TabCloseMotionTests.shown(try #require(strip.cells[item.id]), at: now)) }
            // The store's swap: each stand-in leaves as its tab arrives, in one snapshot, the selection going with the last.
            var tabs = Array(run.rig.model.tabs.dropLast(count))
            var real: [TabItem] = []
            for standIn in standIns {
                let item = TabItem(id: TabID("daemon-\(standIn.id.rawValue)"), title: standIn.title)
                run.rig.model.successors[item.id] = standIn.id
                real.append(item)
            }
            tabs += real
            run.rig.model.tabs = tabs
            run.rig.model.selectedID = real.last?.id
            run.sync()
            #expect(strip.dying.isEmpty, "a stand-in closes for its swap: \(strip.dying.map { $0.rawValue })")
            // One cell for one tab: a swap makes none and leaves none behind.
            #expect(strip.cells.count == run.rig.model.tabs.count, "\(strip.cells.count) cells for \(run.rig.model.tabs.count) tabs after the swap")
            let at = TabCloseMotionTests.latestMoveBegin(Array(strip.cells.values)) ?? now
            for (index, item) in real.enumerated() {
                let cell = try #require(strip.cells[item.id], "the daemon's tab \(item.id.rawValue) has no cell")
                #expect(cell === cellsBefore[index], "\(item.id.rawValue) got a new cell: its stand-in's moves in flight are gone")
                let shows = TabCloseMotionTests.shown(cell, at: at)
                #expect(abs(shows.x - shownBefore[index].x) < 1 && abs(shows.width - shownBefore[index].width) < 1.5,
                        "\(item.id.rawValue) shows at \(shows), its stand-in showed at \(shownBefore[index])")
            }
            for (id, was) in others {
                let shows = TabCloseMotionTests.shown(try #require(strip.cells[id]), at: at)
                #expect(abs(shows.x - was.x) < 1 && abs(shows.width - was.width) < 1.5, "\(id.rawValue) jumped from \(was) to \(shows) in the swap's frame")
            }
            run.watch(Motion.tabs.duration(MotionTween.tabOpen, in: nil) + 2.0 / 120)
            #expect(run.problems.isEmpty, run.report("\(count) stand-ins swapped"))
        }
    }

    /// The daemon answers one New Tab key in the apply that shows the next key's stand-in: the answered tab keeps its
    /// stand-in's cell and the new stand-in opens after it. It was the case that paired none (one stand-in leaving,
    /// two tabs arriving): the answered stand-in closed beside its own tab opening.
    @Test func aStandInReplacedBesideANewStandInKeepsItsCell() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            var run = Run(tabs: 2)
            run.open()
            run.watch(0.09)
            let strip = run.strip
            let standIn = try #require(run.rig.model.tabs.last)
            let cell = try #require(strip.cells[standIn.id], "SETUP: the stand-in has no cell")
            let now = CACurrentMediaTime()
            let was = TabCloseMotionTests.shown(cell, at: now)
            let answered = TabItem(id: TabID("daemon-\(standIn.id.rawValue)"), title: standIn.title)
            let next = TabItem(id: TabID("standin-next"), title: "New tab after it")
            run.rig.model.successors[answered.id] = standIn.id
            run.rig.model.tabs = Array(run.rig.model.tabs.dropLast()) + [answered, next]
            run.rig.model.selectedID = next.id
            run.sync()
            #expect(strip.dying.isEmpty, "a stand-in closes for its swap: \(strip.dying.map { $0.rawValue })")
            #expect(strip.cells.count == run.rig.model.tabs.count, "\(strip.cells.count) cells for \(run.rig.model.tabs.count) tabs after the swap")
            #expect(strip.cells[answered.id] === cell, "the answered tab got a new cell")
            let at = TabCloseMotionTests.latestMoveBegin(Array(strip.cells.values)) ?? now
            let shows = TabCloseMotionTests.shown(cell, at: at)
            #expect(abs(shows.x - was.x) < 1 && abs(shows.width - was.width) < 1.5, "the answered tab jumped from \(was) to \(shows) in the swap's frame")
            let opening = TabCloseMotionTests.shown(try #require(strip.cells[next.id], "the new stand-in has no cell"), at: at)
            #expect(opening.width < was.width, "the new stand-in shows \(opening.width) pt wide in its first frame, the tab before it \(was.width)")
            run.watch(Motion.tabs.duration(MotionTween.tabOpen, in: nil) + 2.0 / 120)
            #expect(run.problems.isEmpty, run.report("a stand-in swapped beside a new one"))
        }
    }
}
