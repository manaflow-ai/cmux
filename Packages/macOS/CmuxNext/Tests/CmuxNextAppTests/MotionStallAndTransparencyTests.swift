import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
import CmuxNextWakeups
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// Regression tests for Track D: transparency text-over-text prevention, direct GPU clip rounding (zero offscreen
/// `clip.mask`), multi-neighbour hole masking, render-server discrete completion steps (500 ms main-thread stall
/// independence), `onMotionActiveChanged`, provisional `ColumnID`/`RowID` echo handoff, and end-append opening moves.
@MainActor
@Suite(.closesItsWindows) struct MotionStallAndTransparencyTests {
    typealias Commit = PaneLayoutCommitTests
    typealias Motion = PaneCommitMotionTests
    typealias Zoom = PaneZoomMotionTests

    /// Returns any non-empty portion of `rect` (screen coordinates, inset by 1 pt) still visible after intersecting
    /// every chained `PaneHoleMaskLayer` on `host.clipView.layer` at normalized progress `part`.
    private static func visibleThroughMaskChain(
        _ host: PaneHostView, in rect: CGRect, at part: CGFloat, on screen: ScreenContentView
    ) -> CGRect? {
        guard let clip = host.clipView.layer else { return nil }
        let inside = rect.insetBy(dx: 1, dy: 1).intersection(screen.convert(host.clipView.bounds, from: host.clipView))
        guard !inside.isNull, inside.width > 0.5, inside.height > 0.5 else { return nil }
        let origin = screen.convert(host.clipView.bounds.origin, from: host.clipView)
        var regions = [inside]
        var cursor = clip.mask
        while let mask = cursor {
            let opaque = mask.backgroundColor.map { $0.alpha > 0 } ?? false
            let base = mask === clip.mask
                ? CGPoint(x: origin.x + mask.frame.minX - clip.bounds.minX, y: origin.y + mask.frame.minY - clip.bounds.minY)
                : CGPoint(x: origin.x + mask.frame.minX, y: origin.y + mask.frame.minY)
            let parts = opaque
                ? [mask.bounds]
                : (mask.sublayers ?? []).filter { !$0.isHidden }.map { Motion.move(of: $0).rect(at: part) }
            var next: [CGRect] = []
            for region in regions {
                for piece in parts {
                    let hit = piece.offsetBy(dx: base.x, dy: base.y).intersection(region)
                    if !hit.isNull, hit.width > 0.5, hit.height > 0.5 { next.append(hit) }
                }
            }
            regions = next
            if regions.isEmpty { return nil }
            cursor = mask.mask
        }
        return regions.first
    }

    /// Asserts `layer` carries a discrete render-server `endOpacityKey` step from `from` to `to` held forward.
    private static func expectEndOpacityStep(
        on layer: CALayer, from: Float, to: Float, label: String
    ) throws -> CAKeyframeAnimation {
        let step = try #require(
            layer.animation(forKey: PaneCommitMotion.endOpacityKey) as? CAKeyframeAnimation,
            "\(label) is missing render-server discrete \(PaneCommitMotion.endOpacityKey) animation"
        )
        #expect(step.keyPath == "opacity", "\(label) keyPath is \(String(describing: step.keyPath))")
        #expect(step.calculationMode == .discrete, "\(label) calculationMode is \(step.calculationMode)")
        #expect(step.fillMode == .forwards, "\(label) fillMode is \(step.fillMode)")
        #expect(!step.isRemovedOnCompletion, "\(label) must hold its final opacity when main thread stalls")
        #expect(step.duration > 0, "\(label) duration must be positive: \(step.duration)")
        let times = (step.keyTimes ?? []).map(\.doubleValue)
        #expect(times == [0, 1, 1], "\(label) keyTimes are \(times), expected [0, 1, 1]")
        let values = (step.values as? [NSNumber])?.map(\.floatValue) ?? []
        #expect(values.count == 2 && abs(values[0] - from) < 0.001 && abs(values[1] - to) < 0.001,
                "\(label) values are \(values), expected [\(from), \(to)]")
        return step
    }

    /// Unzoom hides only the last-frame giver's live layer (`opacity = 0`) under `PaneLastFrameView` (keeping the
    /// container `PaneContentView` and sibling tab-strip chrome at `opacity == 1`), does not track `lastLayer` in
    /// `moved`, masks returning panes' overlay `chrome.layer` under `PaneHoleMaskLayer`, attaches render-server swap
    /// steps in the commit transaction without requiring `finish()`, and restores everything cleanly on `finish()`.
    @Test func unzoomHidesLiveContentMasksReturningChromeAndAttachesDiscreteSwapSteps() throws {
        let unzoom = try Motion.unzooming(frames: 0)
        let harness = unzoom.zoom.harness, screen = unzoom.zoom.screen, host = unzoom.host
        defer { harness.window.closeAfterTest() }
        host.content.wantsLayer = true
        let tabStrip = NSView(frame: CGRect(x: 0, y: 0, width: host.content.bounds.width, height: 28))
        tabStrip.wantsLayer = true
        host.content.addSubview(tabStrip)
        _ = harness.root.advanceFrame(Motion.dt)

        let giverLayer = try #require(unzoom.picture.layer)
        let contentLayer = try #require(host.content.layer)
        let stripLayer = try #require(tabStrip.layer)
        let last = try #require(Motion.lastFrames(on: screen).first)
        let lastLayer = try #require(last.layer)

        #expect(!unzoom.picture.isHidden, "live giver must stay non-hidden so frame presenter is not cancelled")
        #expect(giverLayer.opacity == 0, "live giver opacity must be 0 under PaneLastFrameView to prevent alpha double-draw")
        #expect(contentLayer.opacity == 1, "PaneContentView container opacity must remain 1 so chrome is not blanked")
        #expect(contentLayer.animation(forKey: PaneCommitMotion.endOpacityKey) == nil)
        #expect(stripLayer.opacity == 1, "sibling tab-strip chrome opacity must remain 1 during unzoom")
        #expect(stripLayer.animation(forKey: PaneCommitMotion.endOpacityKey) == nil)
        let giverStep = try Self.expectEndOpacityStep(on: giverLayer, from: 0, to: 1, label: "unzoom giver surface")
        let lastStep = try Self.expectEndOpacityStep(on: lastLayer, from: 1, to: 0, label: "unzoom last frame")
        #expect(abs(giverStep.duration - lastStep.duration) < 0.001, "swap steps must fire at the exact same render-server time")
        #expect(!screen.zoomDim.motion.moved.contains { $0.layer === lastLayer },
                "lastLayer must use track: false so moved does not retain a dropped fullscreen IOSurface until finish")

        for pane: PaneID in ["p1", "p2", "p3"] {
            let other = try #require(harness.root.context.hosts[pane])
            if let ring = other.chrome.layer, ring.opacity > 0 {
                #expect(ring.mask is PaneHoleMaskLayer, "\(pane)'s returning overlay chrome must be cutout-masked during unzoom")
            }
        }

        _ = Motion.toTheEnd(harness, screen)
        #expect(giverLayer.opacity == 1, "live giver opacity must restore to 1 after unzoom ends")
        #expect(giverLayer.animation(forKey: PaneCommitMotion.endOpacityKey) == nil)
        #expect(stripLayer.opacity == 1, "sibling tab-strip chrome opacity must stay 1 after unzoom ends")
        for pane: PaneID in ["p1", "p2", "p3"] {
            let other = try #require(harness.root.context.hosts[pane])
            #expect(!(other.chrome.layer?.mask is PaneHoleMaskLayer), "\(pane)'s chrome cutout mask leaked after unzoom")
        }
    }

    /// Ground strips are skipped for translucent (`alpha < 1`) see-through panes, inserted below `clip` (`zPosition == -1`)
    /// for opaque panes, and carry a discrete render-server `1 -> 0` completion step.
    @Test func groundStripsSkipTranslucentPanesAndSitBelowClipWithEndStepWhenOpaque() throws {
        let (before, after) = Commit.layouts(of: Commit.Change(name: Motion.split.name, holds: false))

        func check(alpha: CGFloat, verify: ([CALayer]) throws -> Void) throws {
            let harness = Commit.Harness(before, focused: Commit.left, holds: false)
            defer { harness.window.closeAfterTest() }
            Motion.movePanes(harness)
            Commit.rest(harness)
            let screen = try #require(harness.screen)
            let content = try #require(harness.provider.contents[Commit.left])
            let area = PaneContentAreaView(frame: content.bounds)
            area.autoresizingMask = [.width, .height]
            let fill = NSView(frame: area.bounds)
            fill.autoresizingMask = [.width, .height]
            fill.wantsLayer = true
            fill.layer?.backgroundColor = NSColor(srgbRed: 0.1, green: 0.2, blue: 0.3, alpha: alpha).cgColor
            area.addSubview(fill)
            content.addSubview(area)
            harness.model.apply(screens: after)
            harness.root.syncWithModel()
            _ = harness.root.advanceFrame(Motion.dt)
            let host = try #require(Motion.hosts(of: screen)[Commit.left])
            let clipSubs = host.clipView.layer?.sublayers ?? []
            let hostSubs = host.layer?.sublayers ?? []
            try verify((clipSubs + hostSubs).filter { $0.name == PaneCommitMotion.groundName })
        }

        try check(alpha: 0.65) { strips in
            #expect(strips.isEmpty, "translucent pane must never receive ground tint strips: \(strips.count)")
        }
        try check(alpha: 1.0) { strips in
            try #require(!strips.isEmpty, "opaque shrinking pane should attach ground strips")
            for strip in strips {
                #expect(strip.zPosition == -1, "ground strip must sit at zPosition -1 behind content, got \(strip.zPosition)")
                _ = try Self.expectEndOpacityStep(on: strip, from: 1, to: 0, label: "ground strip")
            }
        }
    }

    /// Closing the middle pane of three (`p1 | p2 | p3`, even sizing) moves BOTH `p1` and `p3` (`changes.count == 2`).
    /// The leaving `p2` must be cut against both neighbours via chained `PaneHoleMaskLayer`s with zero bleed-through at
    /// 0, 0.5, and 1.0, and carry a discrete `1 -> 0` render-server hide step.
    @Test func multiNeighbourCloseCutsLeavingPaneAgainstAllMovingPanesAndAttachesEndHideStep() throws {
        let three: SplitNode = .split(
            "s1", axis: .horizontal, ratio: 1.0 / 3.0,
            a: .leaf("p1"),
            b: .split("s2", axis: .horizontal, ratio: 0.5, a: .leaf("p2"), b: .leaf("p3"))
        )
        let two: SplitNode = .split("s1", axis: .horizontal, ratio: 0.5, a: .leaf("p1"), b: .leaf("p3"))
        let harness = Commit.Harness(Commit.screen(three), focused: "p2", holds: false)
        defer { harness.window.closeAfterTest() }
        Motion.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        let leaving = try #require(Motion.hosts(of: screen)["p2"])

        var activity: [Bool] = []
        screen.zoomDim.motion.onMotionActiveChanged = { activity.append($0) }

        harness.model.apply(screens: Commit.screen(two))
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Motion.dt)

        try #require(Motion.inFlight(screen), "closing middle pane of three must run commit motion")
        #expect(activity == [true], "onMotionActiveChanged must fire [true] once when motion starts: \(activity)")
        let p1Layer = try #require(Motion.hosts(of: screen)["p1"]?.layer)
        let p3Layer = try #require(Motion.hosts(of: screen)["p3"]?.layer)
        let p1Move = Motion.move(of: p1Layer), p3Move = Motion.move(of: p3Layer)
        try #require(p1Move.moves && p3Move.moves, "both neighbours must move (changes.count >= 2)")

        let firstMask = try #require(leaving.clipView.layer?.mask as? PaneHoleMaskLayer, "leaving pane needs first cutout mask")
        #expect(firstMask.mask is PaneHoleMaskLayer, "leaving pane overlapping 2 moving neighbours must chain 2 PaneHoleMaskLayers")
        for part in [0, 0.5, 1] as [CGFloat] {
            #expect(Self.visibleThroughMaskChain(leaving, in: p1Move.rect(at: part), at: part, on: screen) == nil,
                    "leaving pane bleeds through p1 at \(part)")
            #expect(Self.visibleThroughMaskChain(leaving, in: p3Move.rect(at: part), at: part, on: screen) == nil,
                    "leaving pane bleeds through p3 at \(part)")
        }

        let leavingLayer = try #require(leaving.layer)
        _ = try Self.expectEndOpacityStep(on: leavingLayer, from: 1, to: 0, label: "leaving pane")

        _ = Motion.toTheEnd(harness, screen)
        #expect(activity == [true, false], "onMotionActiveChanged must fire [true, false] once per motion cycle: \(activity)")
        #expect(leaving.clipView.layer?.mask == nil, "leaving pane cutout chain leaked after finish")
    }

    /// `PaneHoleMaskLayer.extent` grows monotonically across interrupted acts so reused additive moves never drift.
    @Test func holeMaskExtentIsMonotonicAcrossInterruptedZoomAndUnzoom() {
        let mask = PaneHoleMaskLayer()
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        mask.place(bounds, hole: CGRect(x: -50, y: 0, width: 500, height: 320), from: CGRect(x: 200, y: 150, width: 200, height: 150))
        let wide = mask.extent
        mask.place(bounds, hole: CGRect(x: 200, y: 150, width: 200, height: 150), from: CGRect(x: 100, y: 50, width: 250, height: 200))
        #expect(mask.extent.contains(wide), "re-placed hole mask shrunk extent from \(wide) to \(mask.extent)")
    }

    /// Direct GPU `cornerRadius` replaces the 4-sublayer offscreen `clip.mask` on moving self-rounding clips.
    @Test func movingSelfRoundingClipUsesDirectCornerRadiusWithoutOffscreenMask() throws {
        let (harness, screen, host) = try Motion.growing("zoom", .borders)
        defer { harness.window.closeAfterTest() }
        let clip = try #require(host.clipView.layer)
        #expect(clip.mask == nil, "moving clip must not use offscreen CALayer.mask")
        #expect(clip.cornerRadius > 0.5 && clip.cornerCurve == .circular && clip.masksToBounds)
        _ = Motion.toTheEnd(harness, screen)
        #expect(clip.cornerRadius == 0 && clip.mask == nil)
    }

    /// Daemon echo replacing synthetic provisional `ColumnID`/`RowID` (`>= 1 << 62`) while preserving exact pane sets
    /// keeps in-flight `PaneCommitMotion` alive and migrates `rowScrolls[oldID]` to `rowScrolls[newID]`.
    @Test func provisionalColumnAndRowIDHandoffPreservesMotionAndRowScrolls() throws {
        let base: UInt64 = 1 << 62
        let provCol = ColumnID("column:\(base + 1)")
        let realCol = ColumnID("column:42")
        let provRow1 = RowID("row:\(base + 10)"), provRow2 = RowID("row:\(base + 11)"), provRow3 = RowID("row:\(base + 12)")
        let realRow1 = RowID("row:101"), realRow2 = RowID("row:102"), realRow3 = RowID("row:103")

        let initial = [LayoutScreen(
            id: "s", name: "Main",
            layout: .columns([LayoutColumn(
                id: provCol, width: 1.0,
                root: .split("v1", axis: .vertical, ratio: 0.5, a: .leaf("p1"), b: .leaf("p2")),
                rows: [
                    LayoutRow(id: provRow1, height: 500, root: .leaf("p1")),
                    LayoutRow(id: provRow2, height: 500, root: .leaf("p2")),
                ]
            )])
        )]
        let withNewRow = [LayoutScreen(
            id: "s", name: "Main",
            layout: .columns([LayoutColumn(
                id: provCol, width: 1.0,
                root: .split("v1", axis: .vertical, ratio: 0.33, a: .leaf("p1"),
                             b: .split("v2", axis: .vertical, ratio: 0.5, a: .leaf("p2"), b: .leaf("p3"))),
                rows: [
                    LayoutRow(id: provRow1, height: 500, root: .leaf("p1")),
                    LayoutRow(id: provRow2, height: 500, root: .leaf("p2")),
                    LayoutRow(id: provRow3, height: 500, root: .leaf("p3")),
                ]
            )])
        )]
        let echoed = [LayoutScreen(
            id: "s", name: "Main",
            layout: .columns([LayoutColumn(
                id: realCol, width: 1.0,
                root: .split("daemon-v1", axis: .vertical, ratio: 0.33, a: .leaf("p1"),
                             b: .split("daemon-v2", axis: .vertical, ratio: 0.5, a: .leaf("p2"), b: .leaf("p3"))),
                rows: [
                    LayoutRow(id: realRow1, height: 500, root: .leaf("p1")),
                    LayoutRow(id: realRow2, height: 500, root: .leaf("p2")),
                    LayoutRow(id: realRow3, height: 500, root: .leaf("p3")),
                ]
            )])
        )]

        #expect(withNewRow[0].layout.hasSameStructure(as: echoed[0].layout),
                "provisional -> daemon ID handoff with identical pane sets must be treated as same structure")
        #expect(withNewRow[0].layout.hasSamePaneSlots(as: echoed[0].layout))

        let harness = Commit.Harness(initial, focused: "p1", holds: false) { $0.rowsEnabledOverride = true }
        defer { harness.window.closeAfterTest() }
        Motion.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)

        harness.model.apply(screens: withNewRow)
        harness.model.focus("p3", notify: false)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Motion.dt)
        try #require(Motion.inFlight(screen), "end-appended provisional row should start commit motion")
        let beforeScroll = try #require(screen.rowScrolls[provCol])
        let beforeState = beforeScroll.state

        harness.model.apply(screens: echoed)
        harness.root.syncWithModel()
        #expect(Motion.inFlight(screen), "daemon ID handoff echo must NOT cancel in-flight PaneCommitMotion")
        #expect(screen.rowScrolls[provCol] == nil, "old provisional column rowScroll key should be retired")
        let afterScroll = try #require(screen.rowScrolls[realCol], "rowScroll must migrate to real daemon ColumnID")
        #expect(afterScroll.state === beforeState, "migrated ColumnScrollState instance must stay identical (no snap)")
    }

    /// An end-appended fitting column (`c1` 0.4 -> `c1` 0.4 + `c2` 0.4, zero overlap) opens with a `PaneCommitMotion`
    /// starting collapsed at its own leading edge instead of popping in one frame.
    @Test func endAppendedFittingColumnAnimatesFromLeadingEdge() throws {
        let one = [LayoutScreen(id: "s", name: "Main", layout: .columns([LayoutColumn(id: "c1", width: 0.4, root: .leaf("p1"))]))]
        let two = [LayoutScreen(id: "s", name: "Main", layout: .columns([
            LayoutColumn(id: "c1", width: 0.4, root: .leaf("p1")),
            LayoutColumn(id: "c2", width: 0.4, root: .leaf("p2")),
        ]))]
        let harness = Commit.Harness(one, focused: "p1", holds: false)
        defer { harness.window.closeAfterTest() }
        Motion.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)

        harness.model.apply(screens: two)
        harness.model.focus("p2", notify: false)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Motion.dt)

        #expect(Motion.inFlight(screen), "end-appended fitting column must animate via PaneCommitMotion")
        let addedLayer = try #require(Motion.hosts(of: screen)["p2"]?.layer)
        let move = Motion.move(of: addedLayer)
        #expect(move.moves, "newly appended column pane must have a layer move")
        #expect(abs(move.start.width) < 0.5, "appended column must start collapsed in width, got \(move.start)")
        #expect(abs(move.start.minX - move.end.minX) < 0.5, "appended column must expand from its leading edge: \(move.start) -> \(move.end)")
    }

    /// `keepUnder` reads pre-change scroll metadata snapshotted in `layoutWillChange` (even though post-`reconcile`
    /// `baseGeometry` no longer contains the closed pane), keeps floating panes `scrollsStrip == false`, and shifts
    /// the retired host when its row column scrolls mid-motion.
    @Test func keepUnderSnapshotsPreChangeRowScrollBasisAndMarksFloatingNonScrolling() throws {
        let col = ColumnID("c1")
        let r1 = RowID("r1"), r2 = RowID("r2"), r3 = RowID("r3")
        let floating = LayoutFloatingPane(pane: "f", frame: CGRect(x: 0.6, y: 0.1, width: 0.3, height: 0.3))
        let row2Split: SplitNode = .split("h2", axis: .horizontal, ratio: 0.5, a: .leaf("p2"), b: .leaf("p4"))
        let before = [LayoutScreen(
            id: "s", name: "Main",
            layout: .columns([LayoutColumn(
                id: col, width: 1.0,
                root: .split("v1", axis: .vertical, ratio: 1.0 / 3.0, a: .leaf("p1"),
                             b: .split("v2", axis: .vertical, ratio: 0.5, a: row2Split, b: .leaf("p3"))),
                rows: [
                    LayoutRow(id: r1, height: 400, root: .leaf("p1")),
                    LayoutRow(id: r2, height: 400, root: row2Split),
                    LayoutRow(id: r3, height: 400, root: .leaf("p3")),
                ]
            )]),
            floating: [floating]
        )]
        let after = [LayoutScreen(
            id: "s", name: "Main",
            layout: .columns([LayoutColumn(
                id: col, width: 1.0,
                root: .split("v1", axis: .vertical, ratio: 1.0 / 3.0, a: .leaf("p1"),
                             b: .split("v2", axis: .vertical, ratio: 0.5, a: .leaf("p4"), b: .leaf("p3"))),
                rows: [
                    LayoutRow(id: r1, height: 400, root: .leaf("p1")),
                    LayoutRow(id: r2, height: 400, root: .leaf("p4")),
                    LayoutRow(id: r3, height: 400, root: .leaf("p3")),
                ]
            )]),
            floating: [floating]
        )]

        let harness = Commit.Harness(before, focused: "p1", holds: false) { $0.rowsEnabledOverride = true }
        defer { harness.window.closeAfterTest() }
        Motion.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        try #require(screen.baseGeometry.rowColumnOfPane["p2"] == col)
        try #require(screen.baseGeometry.floatingCards["f"] != nil)

        let bases = PaneCommitMotion.scrollBases(on: screen)
        let floatBasis = try #require(bases["f"])
        #expect(!floatBasis.scrollsStrip && floatBasis.rowColumn == nil && floatBasis.areaID == nil,
                "floating pane must never scroll with strip/row/area: \(floatBasis)")

        harness.model.apply(screens: after)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Motion.dt)
        try #require(Motion.inFlight(screen), "closing p2 beside p4 in row2 must start commit motion")
        #expect(screen.baseGeometry.rowColumnOfPane["p2"] == nil, "post-reconcile baseGeometry should drop departed p2")

        let entry = try #require(screen.zoomDim.motion.under.first { $0.host.pane == "p2" })
        #expect(entry.scrollsStrip, "departed strip row pane must keep scrollsStrip == true from pre-change snapshot")
        #expect(entry.rowColumn == col, "departed row pane must keep pre-change rowColumn \(col), got \(String(describing: entry.rowColumn))")

        let rowScroll = try #require(screen.rowScrolls[col])
        let beforeY = entry.host.frame.minY
        rowScroll.state.spring.value += 40
        screen.zoomDim.motion.reconcileUnderScroll(on: screen)
        #expect(abs((entry.host.frame.minY - beforeY) + 40) < 0.5,
                "retired under host should track row scroll delta (-40), moved \(entry.host.frame.minY - beforeY)")
    }

    /// Interrupting a `.close` mid-flight with a `.split` retains existing `PaneHoleMaskLayer` cutouts for still-covering
    /// cutters (even ones that do not move in the `.split`), adds/updates cutouts for moving split panes, and does NOT
    /// re-arm opacity from `1` on an `under` host whose prior `endOpacityKey` deadline has already passed.
    @Test func interruptingCloseWithSplitRetainsUnderHoleMasksAndSkipsExpiredOpacityRearm() throws {
        let three: SplitNode = .split(
            "s1", axis: .horizontal, ratio: 1.0 / 3.0,
            a: .leaf("p1"),
            b: .split("s2", axis: .horizontal, ratio: 0.5, a: .leaf("p2"), b: .leaf("p3"))
        )
        let two: SplitNode = .split("s1", axis: .horizontal, ratio: 0.5, a: .leaf("p1"), b: .leaf("p3"))
        let splitLeft: SplitNode = .split(
            "s1", axis: .horizontal, ratio: 0.5,
            a: .split("s3", axis: .horizontal, ratio: 0.5, a: .leaf("p1"), b: .leaf("p4")),
            b: .leaf("p3")
        )

        let harness = Commit.Harness(Commit.screen(three), focused: "p2", holds: false)
        defer { harness.window.closeAfterTest() }
        Motion.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        let leaving = try #require(Motion.hosts(of: screen)["p2"])
        let leavingLayer = try #require(leaving.layer)

        harness.model.apply(screens: Commit.screen(two))
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Motion.dt)
        try #require(Motion.inFlight(screen))
        let initialStep = try Self.expectEndOpacityStep(on: leavingLayer, from: 1, to: 0, label: "initial close leaving")
        try #require(screen.zoomDim.motion.under.count == 1)

        // Simulate a main-thread stall past `close`'s endOpacityKey deadline before an interrupting `.split`.
        screen.zoomDim.motion.under[0].expiresAt = CACurrentMediaTime() - 1

        harness.model.apply(screens: Commit.screen(splitLeft))
        harness.model.focus("p4", notify: false)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Motion.dt)
        try #require(Motion.inFlight(screen))

        let p1 = try #require(Motion.hosts(of: screen)["p1"])
        let p3 = try #require(Motion.hosts(of: screen)["p3"])
        let p4 = try #require(Motion.hosts(of: screen)["p4"])
        var cutterIDs: Set<ObjectIdentifier> = []
        var cursor = leaving.clipView.layer?.mask as? PaneHoleMaskLayer
        while let current = cursor {
            if let id = current.cutterID { cutterIDs.insert(id) }
            cursor = current.mask as? PaneHoleMaskLayer
        }
        #expect(cutterIDs == Set([ObjectIdentifier(p1), ObjectIdentifier(p3), ObjectIdentifier(p4)]),
                "interrupting split must retain p3's mask while updating p1 and adding p4: \(cutterIDs)")

        let p1Move = Motion.move(of: try #require(p1.layer))
        let p3Move = Motion.move(of: try #require(p3.layer))
        let p4Move = Motion.move(of: try #require(p4.layer))
        for part in [0, 0.5, 1] as [CGFloat] {
            #expect(Self.visibleThroughMaskChain(leaving, in: p1Move.rect(at: part), at: part, on: screen) == nil)
            #expect(Self.visibleThroughMaskChain(leaving, in: p3Move.rect(at: part), at: part, on: screen) == nil)
            #expect(Self.visibleThroughMaskChain(leaving, in: p4Move.rect(at: part), at: part, on: screen) == nil)
        }

        let afterEntry = try #require(screen.zoomDim.motion.under.first { $0.host === leaving })
        #expect(afterEntry.expired, "expired under entry must stay marked expired across interrupting act")
        let afterStep = try #require(leavingLayer.animation(forKey: PaneCommitMotion.endOpacityKey) as? CAKeyframeAnimation)
        #expect(abs(afterStep.duration - initialStep.duration) < 0.001,
                "expired under host must NOT be re-armed from opacity 1 to split's longer duration (\(afterStep.duration) vs \(initialStep.duration))")

        _ = Motion.toTheEnd(harness, screen)
        #expect(leaving.clipView.layer?.mask == nil)
    }

    /// Shorter interrupting acts pass `endTime` (`max(remaining, time)`), not their own shorter `time`, to both
    /// `closeOver` (zoom -> unzoom) and `showGround` (unzoom -> split).
    @Test func shorterInterruptingActsPassEndTimeToCloseOverAndShowGround() throws {
        let harness = Commit.Harness(Zoom.screens(), focused: "p4", holds: false)
        defer { harness.window.closeAfterTest() }
        Motion.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)

        let p4Content = try #require(harness.provider.contents["p4"])
        let p4Area = PaneContentAreaView(frame: p4Content.bounds)
        p4Area.autoresizingMask = [.width, .height]
        let picture = Motion.Picture(frame: p4Area.bounds)
        picture.autoresizingMask = [.width, .height]
        p4Area.addSubview(picture)
        p4Content.addSubview(p4Area)

        // Start zoom (~0.27 s), step 1 frame, then interrupt with shorter unzoom (~0.203 s).
        harness.model.apply(screens: Zoom.screens(zoomedOn: "p4"))
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Motion.dt)
        try #require(Motion.inFlight(screen))

        harness.model.apply(screens: Zoom.screens())
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Motion.dt)
        try #require(Motion.inFlight(screen))

        let unzoomTime = CmuxNextDesign.Motion.panes.spring(.unzoom).settlingTime(within: PaneCommitMotion.rest)
        let giverStep = try Self.expectEndOpacityStep(on: try #require(picture.layer), from: 0, to: 1, label: "interrupted unzoom giver")
        let last = try #require(Motion.lastFrames(on: screen).first)
        let lastStep = try Self.expectEndOpacityStep(on: try #require(last.layer), from: 1, to: 0, label: "interrupted unzoom lastFrame")
        #expect(giverStep.duration > unzoomTime + 0.03,
                "closeOver must use remaining zoom endTime, not unzoom time (\(giverStep.duration) <= \(unzoomTime))")
        #expect(abs(giverStep.duration - lastStep.duration) < 0.001)

        // Attach opaque fill on p1 and interrupt again with shorter split (~0.115 s).
        let p1Content = try #require(harness.provider.contents["p1"])
        let p1Area = PaneContentAreaView(frame: p1Content.bounds)
        p1Area.autoresizingMask = [.width, .height]
        let fill = NSView(frame: p1Area.bounds)
        fill.autoresizingMask = [.width, .height]
        fill.wantsLayer = true
        fill.layer?.backgroundColor = NSColor(srgbRed: 0.1, green: 0.2, blue: 0.3, alpha: 1.0).cgColor
        p1Area.addSubview(fill)
        p1Content.addSubview(p1Area)

        let splitP1: SplitNode = .split(
            "r", axis: .horizontal, ratio: 0.5,
            a: .split("a", axis: .vertical, ratio: 0.5,
                      a: .split("p1s", axis: .horizontal, ratio: 0.5, a: .leaf("p1"), b: .leaf("p5")),
                      b: .leaf("p2")),
            b: .split("b", axis: .vertical, ratio: 0.5, a: .leaf("p3"), b: .leaf("p4"))
        )
        harness.model.apply(screens: Commit.screen(splitP1))
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Motion.dt)

        let p1Host = try #require(Motion.hosts(of: screen)["p1"])
        let strips = ((p1Host.clipView.layer?.sublayers ?? []) + (p1Host.layer?.sublayers ?? []))
            .filter { $0.name == PaneCommitMotion.groundName }
        try #require(!strips.isEmpty, "opaque shrinking p1 should attach ground strips")
        let splitTime = CmuxNextDesign.Motion.panes.spring(.split).settlingTime(within: PaneCommitMotion.rest)
        for strip in strips {
            let stripStep = try Self.expectEndOpacityStep(on: strip, from: 1, to: 0, label: "interrupted split ground")
            #expect(stripStep.duration > splitTime + 0.05,
                    "showGround must use remaining endTime, not split time (\(stripStep.duration) <= \(splitTime))")
        }
    }

    /// `PaneOverlayView.setExcluded(_:)` preserves an active `PaneHoleMaskLayer` by chaining it behind the exclusion
    /// `CAShapeLayer`, promotes it back when exclusions clear, and `PaneCommitMotion`'s `uncut` detaches only the
    /// `PaneHoleMaskLayer` without disturbing the exclusion `CAShapeLayer`.
    @Test func overlayExclusionChainsHoleMaskAndUncutPreservesExclusionShape() throws {
        let unzoom = try Motion.unzooming(frames: 1)
        let harness = unzoom.zoom.harness, screen = unzoom.zoom.screen
        defer { harness.window.closeAfterTest() }
        let p1 = try #require(harness.root.context.hosts["p1"])
        let ring = try #require(p1.chrome.layer)
        let hole = try #require(ring.mask as? PaneHoleMaskLayer)

        p1.chrome.setExcluded([CGRect(x: 0, y: 0, width: 40, height: 40)])
        let shape = try #require(ring.mask as? CAShapeLayer)
        #expect(shape.mask === hole, "setExcluded must chain existing PaneHoleMaskLayer on shape.mask")

        p1.chrome.setExcluded([CGRect(x: 0, y: 0, width: 60, height: 40)])
        #expect(ring.mask === shape && shape.mask === hole, "updating exclusion rects must retain chained hole mask")

        screen.zoomDim.motion.finish()
        #expect(ring.mask === shape, "finish/uncut must preserve the exclusion CAShapeLayer")
        #expect(shape.mask == nil, "finish/uncut must detach the chained PaneHoleMaskLayer")

        // `cutChrome` when `CAShapeLayer` is already installed chains behind `shape.mask` and `uncutChrome` cleans it.
        let change = PaneCommitMotion.Change(host: unzoom.host, old: unzoom.whole, new: unzoom.host.frame)
        screen.zoomDim.motion.cutChrome([p1], by: change, .unzoom, duration: 0.2)
        #expect(ring.mask === shape && shape.mask is PaneHoleMaskLayer)
        screen.zoomDim.motion.uncutChrome()
        #expect(ring.mask === shape && shape.mask == nil)

        // Clearing exclusion rects while a hole mask is chained promotes the hole mask back onto `layer.mask`.
        let standalone = PaneOverlayView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        let standaloneLayer = try #require(standalone.layer)
        let standaloneHole = PaneHoleMaskLayer()
        standaloneLayer.mask = standaloneHole
        standalone.setExcluded([CGRect(x: 0, y: 0, width: 50, height: 50)])
        let standaloneShape = try #require(standaloneLayer.mask as? CAShapeLayer)
        #expect(standaloneShape.mask === standaloneHole)
        standalone.setExcluded([])
        #expect(standaloneLayer.mask === standaloneHole && standaloneShape.mask == nil)
    }

    /// Verifies `stepOpacity` clamps non-positive/NaN durations safely, `beginRiding` waits until `panesPlaced`
    /// (not `sizesWillChange`), and `finish()` fires `onMotionActiveChanged(false)` before `endLiveMotionHold`.
    @Test func stepOpacityClampDeferredRidingAndFinishCallbackOrder() throws {
        for bad in [0, -0.5, Double.nan] as [TimeInterval] {
            let step = CmuxNextDesign.Motion.panes.stepOpacity(from: 1, to: 0, after: bad)
            #expect(step.duration > 0 && step.duration < 0.001, "invalid duration \(bad) must not fall back to CA 0.25 s default: \(step.duration)")
            let values = (step.values as? [NSNumber])?.map(\.floatValue) ?? []
            #expect(values == [0, 0], "invalid duration \(bad) must hold final opacity immediately: \(values)")
        }

        let previousLive = MainFrameBudget.live
        let budget = MainFrameBudget()
        MainFrameBudget.live = budget
        defer { _ = budget; MainFrameBudget.live = previousLive }

        let (before, after) = Commit.layouts(of: Commit.Change(name: Motion.split.name, holds: false))
        let harness = Commit.Harness(before, focused: Commit.left, holds: false)
        defer { harness.window.closeAfterTest() }
        Motion.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)

        var events: [String] = []
        screen.zoomDim.motion.onMotionActiveChanged = { events.append("active:\($0)") }
        budget.onMotionHoldEnded = { events.append("holdEnded") }
        Motion.forgetRides(harness)

        harness.model.apply(screens: after)
        harness.root.syncWithModel()
        #expect(Motion.heard(harness, Commit.left).isEmpty,
                "beginRiding must not run early in sizesWillChange before place(_:anchor:) updates wanted")

        _ = harness.root.advanceFrame(Motion.dt)
        #expect(Motion.heard(harness, Commit.left) == ["begin"])
        screen.zoomDim.motion.finish()
        #expect(events == ["active:true", "active:false", "holdEnded"],
                "onMotionActiveChanged(false) must run before endLiveMotionHold drains waiters: \(events)")
    }
}
