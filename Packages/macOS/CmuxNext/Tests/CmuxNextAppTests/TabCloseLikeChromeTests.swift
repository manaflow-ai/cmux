import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// Aziz 2026-12-07: "when closing horizontal tabs the animation basically gets rid of the text and then animatedly
/// shrinks the width of the tab from the edge which has the icon. im not sure if this is correct, but just make sure
/// it's done like chrome".
///
/// Chrome, read frame by frame from his recording of it (seven tabs that share the strip, Cmd-W on the selected last
/// tab, then Cmd-Shift-T, twice): a close runs 200 ms on 1-(1-t)^2. In its first frame the selection moves and the
/// closing tab loses its selected shape. From then on it is an inactive tab at each width: its left edge rides the
/// previous tab's right edge, its favicon keeps its place from that edge, its title stays where it was and is cut
/// where the tab ends, down to a sliver, then the favicon is cut the same way. Nothing fades, and the tabs left take
/// its room on the same curve, edge to edge with it. A reopened tab grows back at its old place on the same curve,
/// selected from its first frame.
///
/// cmux hid the closing tab's title in the close's first frame: the rule that hides a title cut to a sliver
/// (`TabCell.layoutParts`) read the close's end width, where no title has room, and nothing kept the title for the
/// frames before it.
///
/// The seam is `TabCloseMotionTests`': the strip in the app's pane content in no window, each 120 Hz tick read from
/// the layers' animations at the move's begin plus k/120 s, as the render server evaluates them.
@MainActor @Suite(.serialized) struct TabCloseLikeChromeTests {
    /// What one tab draws on one tick.
    struct Frame {
        var tick: Int
        /// The tab's left edge in the strip and its width.
        var x: CGFloat
        var width: CGFloat
        var iconOpacity: Float
        /// The icon's left edge in the tab.
        var iconX: CGFloat
        var titleOpacity: Float
        /// The title's left edge in the tab, and where its clip ends there (its whole width with no clip).
        var titleX: CGFloat
        var titleEnd: CGFloat
        var closeOpacity: Float

        var line: String {
            String(format: "tick %2d: x %6.1f width %6.1f | icon %.0f at %4.1f | title %.0f at %4.1f to %5.1f | x %.0f",
                   tick, x, width, iconOpacity, iconX, titleOpacity, titleX, titleEnd, closeOpacity)
        }
    }

    static func frame(_ cell: TabCell, tick: Int, at time: CFTimeInterval) -> Frame {
        let shown = TabCloseMotionTests.shown(cell, at: time)
        let icon = TabOpenRestFormTests.position(cell.iconLayer, at: time)
        let title = cell.titleLayer
        let titleX = TabOpenRestFormTests.position(title, at: time).x - title.bounds.width * title.anchorPoint.x
        var titleEnd = titleX + title.bounds.width
        if let mask = title.mask {
            let position = MotionPath(mask, "position", now: time).value(at: time)
            let size = MotionPath(mask, "bounds.size", now: time).value(at: time)
            titleEnd = titleX + position.x + size.x * (1 - mask.anchorPoint.x)
        }
        return Frame(tick: tick, x: shown.x, width: shown.width,
                     iconOpacity: TabOpenRestFormTests.opacity(cell.iconLayer, at: time),
                     iconX: icon.x - cell.iconLayer.bounds.width * cell.iconLayer.anchorPoint.x,
                     titleOpacity: TabOpenRestFormTests.opacity(title, at: time), titleX: titleX, titleEnd: titleEnd,
                     closeOpacity: TabOpenRestFormTests.opacity(cell.closeGlyphLayer, at: time))
    }

    /// The media time `cell`'s parts start to follow its width: the layout pass that began the move adds their
    /// keyframes a moment after the move's own begin (`TabCell.retimeInner`), and the commit that shows the move's
    /// first frame comes after both. The ticks start there: before it the parts read as their end state.
    static func firstFrame(_ cell: TabCell, moveBegin: CFTimeInterval) -> CFTimeInterval {
        var layers = cell.layer.sublayers ?? []
        if let mask = cell.titleLayer.mask { layers.append(mask) }
        let begins = layers.flatMap { layer in
            (layer.animationKeys() ?? []).filter { $0.hasPrefix(TabCell.innerKeyPrefix) || $0.hasPrefix(TitleFade.followKey) }
                .compactMap { key in layer.animation(forKey: key).map { layer.convertTime($0.beginTime, to: nil) } }
        }
        return max(moveBegin, begins.min() ?? moveBegin)
    }

    /// Every layer of `strip`, each once: its views' layers with their sublayers and masks. Found from the views. In
    /// this rig (no window) a walk down from the strip's own layer reaches no tab's layer: on the first run of these
    /// suites (2026-12-08) nothing aged, and a tab "90 ms into its open" was 2.5 pt wide.
    static func layers(of strip: TabStripView) -> [CALayer] {
        var seen: Set<ObjectIdentifier> = []
        var found: [CALayer] = []
        var views: [NSView] = [strip]
        while let view = views.popLast() {
            views.append(contentsOf: view.subviews)
            var pending: [CALayer] = []
            if let layer = view.layer { pending.append(layer) }
            while let layer = pending.popLast() {
                guard seen.insert(ObjectIdentifier(layer)).inserted else { continue }
                found.append(layer)
                if let mask = layer.mask { pending.append(mask) }
                pending.append(contentsOf: layer.sublayers ?? [])
            }
        }
        return found
    }

    /// What `strip` shows `seconds` later, with no wait: every animation in it begins that much earlier. A close
    /// after it starts over the one before part of its way, as a second Cmd-W a moment later does.
    /// Returns how many animations it made older: none, with a move in flight, is a helper that lets no time pass.
    @discardableResult
    static func age(_ strip: TabStripView, by seconds: CFTimeInterval) -> Int {
        guard seconds > 0 else { return 0 }
        var aged = 0
        for layer in layers(of: strip) {
            for key in layer.animationKeys() ?? [] {
                guard let running = layer.animation(forKey: key), running.beginTime != 0,
                      let earlier = running.copy() as? CAAnimation else { continue }
                earlier.beginTime -= seconds
                layer.removeAnimation(forKey: key)
                layer.add(earlier, forKey: key)
                aged += 1
            }
        }
        return aged
    }

    /// The left edge `layer` shows at media time `time`, in its superlayer.
    static func shownX(_ layer: CALayer, at time: CFTimeInterval) -> CGFloat {
        MotionPath(layer, "position").value(at: time).x - layer.anchorPoint.x * layer.bounds.width
    }

    /// 1-(1-t)^2, Chrome's EASE_OUT: the strip's tween (design-tokens.json `motion.tweens`).
    static func eased(_ t: Double) -> CGFloat { CGFloat(1 - (1 - min(1, max(0, t))) * (1 - min(1, max(0, t)))) }

    static func tabs(_ count: Int) -> [TabItem] {
        (0..<count).map { TabItem(id: TabID("tab\($0)"), title: "Tab \($0) with a title long enough to clip") }
    }

    /// A failure's text: the first `limit` problems, then every tick under `heading`.
    static func report(_ problems: [String], limit: Int = 12, heading: String = "every tick:", table: [String]) -> String {
        var lines = Array(problems.prefix(limit))
        lines.append("")
        lines.append(heading)
        lines.append(contentsOf: table)
        return lines.joined(separator: "\n")
    }

    enum Close: String, CaseIterable, CustomTestStringConvertible {
        /// Four tabs at their full width; Cmd-W on the selected last one.
        case fewSelectedLast
        /// Four tabs; Cmd-W on the selected second one.
        case fewSelectedMiddle
        /// Four tabs; a tab that is not selected closes.
        case fewBackground
        /// Tabs that share the strip under their full width (the recording's case); Cmd-W on the selected last one.
        case manySelectedLast
        /// Tabs that share the strip; a tab that is not selected closes.
        case manyBackground

        var testDescription: String { rawValue }

        /// The tab count, the tab that closes, the selected tab before it and after it.
        var plan: (count: Int, closes: Int, selected: Int, next: Int) {
            switch self {
            case .fewSelectedLast: (4, 3, 3, 2)
            case .fewSelectedMiddle: (4, 1, 1, 2)
            case .fewBackground: (4, 2, 0, 0)
            case .manySelectedLast: (9, 8, 8, 7)
            case .manyBackground: (9, 5, 1, 1)
            }
        }
    }

    /// A close, tick by tick: the closing tab's width is the tween's, its left edge is the previous tab's right edge
    /// and its right edge the next tab's left one, its icon and its title keep their places in it, and the title shows
    /// on every tick that leaves it room, cut where the tab ends. It never shows an x: it is an inactive tab at once.
    @Test(arguments: Close.allCases)
    func aClosingTabKeepsItsIconAndItsTitleCutAtItsEnd(_ which: Close) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let plan = which.plan
            let items = Self.tabs(plan.count)
            let rig = TabCloseMotionTests.rig(items, selected: items[plan.selected].id)
            let strip = rig.strip
            try #require(TabCloseMotionTests.moveKeys(strip).isEmpty, "SETUP: a strip move runs before the close")
            let closed = items[plan.closes].id
            let widthBefore = try #require(strip.cells[closed]).layer.bounds.width
            if which == .manySelectedLast || which == .manyBackground {
                try #require(widthBefore < strip.metrics.maxTabWidth - 1, "SETUP: \(plan.count) tabs do not share the strip (\(widthBefore) pt each)")
            }

            rig.model.selectedID = items[plan.next].id
            rig.model.tabs.remove(at: plan.closes)
            strip.sync(fromModel: true)
            rig.pane.layoutSubtreeIfNeeded()

            let cell = try #require(strip.cells[closed], "the closed tab left the strip in the close's frame: no shrink")
            // The close's first frame: the selection moved, and the closing tab is an inactive tab that clips to its width.
            #expect(!cell.isSelected, "the closing tab keeps its selected shape")
            #expect(strip.cells[items[plan.next].id]?.isSelected == true, "the selection did not move in the close's frame")
            #expect(cell.layer.masksToBounds, "the closing tab does not clip what no longer fits")
            // What it shows as it closes: the form of an inactive tab of its width when the close began.
            let form = cell.visibility
            try #require(form.showsIcon && form.showsTitle, "SETUP: a tab \(widthBefore) pt wide shows no icon or no title: \(form)")
            #expect(!form.showsClose, "the closing tab shows an x: it is not hovered and not selected")

            let m = cell.metrics
            let height = cell.layer.bounds.height
            let iconX = m.contentLeadingInset
            let titleX = iconX + m.iconSize + m.iconTitleSpacing
            /// The title's room in a tab `width` wide: from its place to the content's trailing inset.
            @MainActor func room(_ width: CGFloat) -> CGFloat { m.pillFrame(slotWidth: width, height: height).width - m.contentTrailingInset - titleX }

            var previous: TabCell?
            var next: TabCell?
            if plan.closes > 0 { previous = try #require(strip.cells[items[plan.closes - 1].id]) }
            if plan.closes + 1 < items.count { next = try #require(strip.cells[items[plan.closes + 1].id]) }
            let begin = try #require(TabCloseMotionTests.moveBegin([cell]), "the close started no strip move")
            let seconds = Motion.tabs.duration(MotionTween.tabClose, in: nil)
            try #require(seconds > 3.0 / 120, "SETUP: the close tween does not animate (\(seconds) s)")
            let endWidth = strip.metrics.chrome.closeEndWidth
            let first = Self.firstFrame(cell, moveBegin: begin)
            try #require(first - begin < seconds / 2, "SETUP: the close's layout took \(first - begin) s of its \(seconds) s")
            let ticks = Int(((begin + seconds - first) * 120).rounded(.up))
            let rightBefore = TabCloseMotionTests.shown(cell, at: begin).x + widthBefore

            var problems: [String] = []
            var table: [String] = []
            var titled = 0
            var widthBeforeTick = widthBefore
            for k in 0...ticks {
                let time = first + Double(k) / 120
                let frame = Self.frame(cell, tick: k, at: time)
                table.append(frame.line)
                // The parts are sampled per display frame and a change of form holds one sample (`MotionPath.keyframes`
                // steps), so the title's clip may still be the one of the tick before.
                let roomBeforeTick = room(widthBeforeTick)
                widthBeforeTick = frame.width
                // The width is the tween's on every tick.
                let tween = widthBefore + (endWidth - widthBefore) * Self.eased((time - begin) / seconds)
                if abs(frame.width - tween) > 0.75 { problems.append("tick \(k): \(frame.width) pt wide, the tween is at \(tween)") }
                // Edge to edge with its neighbours: nothing shows between them, and neither covers it.
                if let previous {
                    let edge = TabCloseMotionTests.shown(previous, at: time)
                    let gap = frame.x - (edge.x + edge.width)
                    if gap > 0.5 || gap < -endWidth - 0.5 { problems.append("tick \(k): its left edge is \(gap) pt from the previous tab's right edge") }
                }
                if let next {
                    let gap = TabCloseMotionTests.shown(next, at: time).x - (frame.x + frame.width)
                    if abs(gap) > 0.5 { problems.append("tick \(k): the next tab's left edge is \(gap) pt from its right edge") }
                } else if which == .manySelectedLast, abs(frame.x + frame.width - rightBefore) > 0.75 {
                    // The recording's case: the tabs left grow into its room, so its right edge stays where the strip ends.
                    problems.append("tick \(k): its right edge moved \(frame.x + frame.width - rightBefore) pt in a strip the tabs still fill")
                }
                guard frame.width >= 1 else { continue }
                if frame.closeOpacity > 0.001 { problems.append("tick \(k): the x shows (opacity \(frame.closeOpacity))") }
                if frame.iconOpacity < 0.999 { problems.append("tick \(k): the icon is hidden (opacity \(frame.iconOpacity))") }
                if abs(frame.iconX - iconX) > 0.5 { problems.append("tick \(k): the icon is at \(frame.iconX) in the tab, not \(iconX)") }
                // The title: there while the width leaves it a point of room, where it was, cut where its room ends.
                let titleRoom = room(frame.width)
                guard titleRoom >= 1 else { continue }
                titled += 1
                if frame.titleOpacity < 0.999 { problems.append("tick \(k): the title is hidden (opacity \(frame.titleOpacity)) with \(titleRoom) pt of room") }
                if abs(frame.titleX - titleX) > 0.5 { problems.append("tick \(k): the title is at \(frame.titleX) in the tab, not \(titleX)") }
                if frame.titleEnd > titleX + roomBeforeTick + 1.5 {
                    problems.append("tick \(k): the title runs to \(frame.titleEnd), past its room's end \(titleX + titleRoom)")
                }
                if frame.titleEnd < titleX + titleRoom - 1.5 {
                    problems.append("tick \(k): the title is cut at \(frame.titleEnd), before its room's end \(titleX + titleRoom)")
                }
            }
            #expect(titled >= 3, "SETUP: only \(titled) ticks leave the title room")
            let report = Self.report(problems, table: table)
            #expect(problems.isEmpty, Comment(rawValue: "\(which.rawValue): \(problems.count) problems\n\(report)"))
        }
    }

    enum Row: String, CaseIterable, CustomTestStringConvertible {
        case two, three, four, five, six
        /// Six closes in one turn of the main thread (a script's burst).
        case sixAtOnce
        /// Three closes, each after the one before has run most of its way.
        case threeApart

        var testDescription: String { rawValue }

        /// How many tabs close, and the seconds between two closes.
        var plan: (closes: Int, gap: CFTimeInterval) {
            switch self {
            case .two: (2, 0.035)
            case .three: (3, 0.035)
            case .four: (4, 0.035)
            case .five: (5, 0.035)
            case .six: (6, 0.035)
            case .sixAtOnce: (6, 0)
            case .threeApart: (3, 0.15)
            }
        }
    }

    /// Cmd-W again and again on the last of nine tabs: two to six tabs close in a row, each while the ones before
    /// still shrink, and the strip goes from tabs that share it to tabs at their full width with room to spare.
    /// On every tick the tabs stand edge to edge in their order, closing ones too (no gap but a closing tab's own
    /// shrinking width, no tab over another), the + keeps its distance from the last tab, and each closing tab shows
    /// its icon and its title for as long as its width leaves them room.
    @Test(arguments: Row.allCases)
    func tabsClosedInARowStayEdgeToEdgeAndKeepTheirTitles(_ which: Row) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let plan = which.plan
            let items = Self.tabs(9)
            let rig = TabCloseMotionTests.rig(items, selected: items[8].id)
            let strip = rig.strip
            try #require(TabCloseMotionTests.moveKeys(strip).isEmpty, "SETUP: a strip move runs before the closes")
            let every = try items.map { try #require(strip.cells[$0.id]) }
            let plus = try #require(strip.newTabButton.layer, "SETUP: the + has no layer")
            try #require(!strip.newTabButton.isHidden, "SETUP: the strip shows no +")

            var closing: [TabCell] = []
            for n in 0..<plan.closes {
                if n > 0, plan.gap > 0 {
                    let aged = Self.age(strip, by: plan.gap)
                    try #require(aged > 0, "SETUP: close \(n + 1): no animation of the strip aged, so no time passed since the close before")
                }
                let index = items.count - 1 - n
                rig.model.selectedID = items[index - 1].id
                rig.model.tabs.removeAll { $0.id == items[index].id }
                strip.sync(fromModel: true)
                rig.pane.layoutSubtreeIfNeeded()
                let cell = try #require(strip.cells[items[index].id], "close \(n + 1): the closed tab left the strip in the close's frame: no shrink")
                #expect(!cell.isSelected, "close \(n + 1): the closing tab keeps its selected shape")
                #expect(strip.cells[items[index - 1].id]?.isSelected == true, "close \(n + 1): the selection did not move in the close's frame")
                #expect(cell.visibility.showsIcon && cell.visibility.showsTitle && !cell.visibility.showsClose,
                        "close \(n + 1): the closing tab's form is \(cell.visibility), not an inactive tab's icon and title")
                closing.append(cell)
            }

            let staying = Array(every.dropLast(plan.closes))
            // At rest: the + after the last tab that stays.
            let restGap = plus.frame.minX - (staying.map { $0.layer.frame.maxX }.max() ?? 0)
            let m = every[0].metrics
            let height = every[0].layer.bounds.height
            let titleX = m.contentLeadingInset + m.iconSize + m.iconTitleSpacing
            @MainActor func room(_ width: CGFloat) -> CGFloat { m.pillFrame(slotWidth: width, height: height).width - m.contentTrailingInset - titleX }

            let begin = try #require(TabCloseMotionTests.latestMoveBegin(every), "the closes started no strip move")
            let seconds = Motion.tabs.duration(MotionTween.tabClose, in: nil)
            try #require(seconds > 3.0 / 120, "SETUP: the close tween does not animate (\(seconds) s)")
            let first = closing.map { Self.firstFrame($0, moveBegin: begin) }.max() ?? begin
            try #require(first - begin < seconds / 2, "SETUP: the closes' layout took \(first - begin) s of the tween's \(seconds) s")
            let ticks = Int(((begin + seconds - first) * 120).rounded(.up)) + 1

            var problems: [String] = []
            var table: [String] = []
            var titled = 0
            for k in 0...ticks {
                let time = first + Double(k) / 120
                let shown = every.map { TabCloseMotionTests.shown($0, at: time) }
                table.append("tick \(k): " + shown.map { String(format: "%.1f+%.1f", $0.x, $0.width) }.joined(separator: " "))
                for (index, pair) in zip(shown, shown.dropFirst()).enumerated() {
                    let gap = pair.1.x - (pair.0.x + pair.0.width)
                    if abs(gap) > 0.5 { problems.append("tick \(k): tab \(index + 1) starts \(gap) pt from the end of tab \(index)") }
                }
                let end = shown.map { $0.x + $0.width }.max() ?? 0
                let gap = Self.shownX(plus, at: time) - end
                if abs(gap - restGap) > 0.75 { problems.append("tick \(k): the + is \(gap) pt after the last tab, \(restGap) at rest") }
                for (n, cell) in closing.enumerated() {
                    let frame = Self.frame(cell, tick: k, at: time)
                    guard frame.width >= 1 else { continue }
                    if frame.closeOpacity > 0.001 { problems.append("tick \(k): closing tab \(n + 1) shows an x") }
                    if frame.iconOpacity < 0.999 { problems.append("tick \(k): closing tab \(n + 1), \(frame.width) pt wide, hides its icon") }
                    guard room(frame.width) >= 1 else { continue }
                    titled += 1
                    if frame.titleOpacity < 0.999 {
                        problems.append("tick \(k): closing tab \(n + 1), \(frame.width) pt wide, hides its title with \(room(frame.width)) pt of room")
                    }
                }
            }
            #expect(titled >= 3, "SETUP: only \(titled) tab ticks leave a title room")
            let report = Self.report(problems, heading: "every tick (x+width per tab):", table: table)
            #expect(problems.isEmpty, Comment(rawValue: "\(which.rawValue): \(problems.count) problems\n\(report)"))
        }
    }

    enum Reopen: String, CaseIterable, CustomTestStringConvertible {
        /// The last of four tabs comes back.
        case fewLast
        /// The second of four tabs comes back.
        case fewMiddle
        /// The last of the tabs that share the strip comes back (the recording's case).
        case manyLast

        var testDescription: String { rawValue }

        /// The tab count with the reopened tab, and its place.
        var plan: (count: Int, index: Int) {
            switch self {
            case .fewLast: (4, 3)
            case .fewMiddle: (4, 1)
            case .manyLast: (9, 8)
            }
        }
    }

    /// A reopen (Cmd-Shift-T puts the tab back at its place, selected), tick by tick: its width is the open tween's
    /// from nothing to its slot, its left edge is the previous tab's right edge and its right edge the next tab's left
    /// one, and it is the selected tab from its first frame. It shows its rest form on every tick, laid out at rest and
    /// uncovered by its growing width (`TabOpenRestFormTests`, Leo 2026-11-23); Chrome lays an opening tab out again at
    /// each width (its x first, then its favicon, then its title).
    @Test(arguments: Reopen.allCases)
    func aReopenedTabGrowsBackAtItsPlaceSelected(_ which: Reopen) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let plan = which.plan
            let items = Self.tabs(plan.count)
            var without = items
            let reopened = without.remove(at: plan.index)
            let rig = TabCloseMotionTests.rig(without, selected: without[max(0, plan.index - 1)].id)
            let strip = rig.strip
            try #require(TabCloseMotionTests.moveKeys(strip).isEmpty, "SETUP: a strip move runs before the reopen")

            rig.model.tabs.insert(reopened, at: plan.index)
            rig.model.selectedID = reopened.id
            strip.sync(fromModel: true)
            rig.pane.layoutSubtreeIfNeeded()

            let cell = try #require(strip.cells[reopened.id], "the reopened tab has no cell")
            #expect(cell.isSelected, "the reopened tab is not selected in its first frame")
            #expect(strip.cells[without[max(0, plan.index - 1)].id]?.isSelected == false, "the tab selected before keeps the selection")
            let begin = try #require(TabCloseMotionTests.moveBegin([cell]), "the reopen started no strip move")
            let seconds = Motion.tabs.duration(MotionTween.tabOpen, in: nil)
            try #require(seconds > 3.0 / 120, "SETUP: the open tween does not animate (\(seconds) s)")
            let startWidth = strip.metrics.chrome.openStartWidth
            let restWidth = cell.layer.bounds.width
            let restIcon = cell.iconLayer.position.x - cell.iconLayer.bounds.width * cell.iconLayer.anchorPoint.x
            let restTitle = cell.titleLayer.frame.minX
            try #require(cell.visibility.showsTitle, "SETUP: the reopened tab shows no title at rest (\(restWidth) pt)")
            var previous: TabCell?
            var next: TabCell?
            if plan.index > 0 { previous = try #require(strip.cells[items[plan.index - 1].id]) }
            if plan.index + 1 < items.count { next = try #require(strip.cells[items[plan.index + 1].id]) }
            let first = Self.firstFrame(cell, moveBegin: begin)
            try #require(first - begin < seconds / 2, "SETUP: the reopen's layout took \(first - begin) s of its \(seconds) s")
            let ticks = Int(((begin + seconds - first) * 120).rounded(.up))

            var problems: [String] = []
            var table: [String] = []
            for k in 0...ticks {
                let time = first + Double(k) / 120
                let frame = Self.frame(cell, tick: k, at: time)
                table.append(frame.line)
                let tween = startWidth + (restWidth - startWidth) * Self.eased((time - begin) / seconds)
                if abs(frame.width - tween) > 0.75 { problems.append("tick \(k): \(frame.width) pt wide, the tween is at \(tween)") }
                if let previous {
                    let edge = TabCloseMotionTests.shown(previous, at: time)
                    let gap = frame.x - (edge.x + edge.width)
                    if gap > 0.5 || gap < -startWidth - 0.5 { problems.append("tick \(k): its left edge is \(gap) pt from the previous tab's right edge") }
                }
                if let next {
                    let gap = TabCloseMotionTests.shown(next, at: time).x - (frame.x + frame.width)
                    if abs(gap) > 0.5 { problems.append("tick \(k): the next tab's left edge is \(gap) pt from its right edge") }
                }
                guard frame.width >= 1 else { continue }
                if frame.iconOpacity < 0.999 || abs(frame.iconX - restIcon) > 0.5 {
                    problems.append("tick \(k): the icon shows \(frame.iconOpacity) at \(frame.iconX), not at its rest \(restIcon)")
                }
                if frame.titleOpacity < 0.999 || abs(frame.titleX - restTitle) > 0.5 {
                    problems.append("tick \(k): the title shows \(frame.titleOpacity) at \(frame.titleX), not at its rest \(restTitle)")
                }
            }
            let report = Self.report(problems, table: table)
            #expect(problems.isEmpty, Comment(rawValue: "\(which.rawValue): \(problems.count) problems\n\(report)"))
        }
    }

    /// Reduce Motion: the reopened tab is at its place at its full width in the reopen's frame, and nothing moves.
    @Test func reduceMotionShowsAReopenedTabAtOnce() throws {
        try TabCloseMotionTests.withMotion(reduce: true) {
            let items = Self.tabs(4)
            let rig = TabCloseMotionTests.rig(Array(items.dropLast()), selected: items[2].id)
            let strip = rig.strip
            rig.model.tabs.append(items[3])
            rig.model.selectedID = items[3].id
            strip.sync(fromModel: true)
            rig.pane.layoutSubtreeIfNeeded()
            let cell = try #require(strip.cells[items[3].id], "the reopened tab has no cell")
            #expect(TabCloseMotionTests.moveKeys(strip).isEmpty, "the reopen started strip moves under Reduce Motion")
            let now = CACurrentMediaTime()
            let shown = TabCloseMotionTests.shown(cell, at: now)
            #expect(abs(shown.width - cell.layer.bounds.width) < 0.5 && shown.width > 1, "the reopened tab shows \(shown.width) pt wide, not its slot")
            #expect(cell.titleLayer.opacity > 0.999, "the reopened tab's title is hidden")
        }
    }
}
