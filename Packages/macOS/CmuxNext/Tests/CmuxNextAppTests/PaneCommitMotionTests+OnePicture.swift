import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// `PaneCommitMotionTests`, one picture at each point: in each frame of a pane's move, each point of the screen shows
/// the content of at most one pane. A pane that a close took out stays under the panes that take its room until the
/// motion's end, and a pane over it hides nothing in a see-through window: the pane under shows only where no pane over
/// it is. Before, a close with two panes that move (the middle of three columns: both neighbours grow; the first
/// column: two panes move) cut no hole, and a close beside a pane that shows at its place at once (a page, which does
/// not ride) cut no hole for that pane: the text of two panes showed at one place for 30 to 250 ms.
///
/// The oracle reads the real layers that the render server gets, at each moment of the motion: each animation at the
/// place that its own spring (mass, stiffness, damping) gives it at its act's time, and an act that came before the
/// newest one that much further on its way. So a hole on another spring than its pane, or a hole that starts at
/// another time, shows as a fault. At each moment each shown pane draws its host's rect less the holes of the masks on
/// its clip; every point that two panes draw is a fault. A pane that a gate of the motion hides then draws nothing, and
/// a pane that shows with less than no room is a fault (`PaneCommitMotionTests+OnePictureRoom`).
extension PaneCommitMotionTests {
    /// The act of a motion key `pane.commit.<serial>.<key path>`: `pane.commit.<serial>`. Nil for another key.
    static func act(of key: String) -> String? {
        let parts = key.split(separator: ".", maxSplits: 3)
        guard parts.count >= 3, parts[0] == "pane", parts[1] == "commit", Int(parts[2]) != nil else { return nil }
        return parts[0...2].joined(separator: ".")
    }

    /// The part of its way that `animation` has gone `time` seconds after its start: a spring from rest on its own mass,
    /// stiffness and damping, at its end from its duration on; another animation goes in a straight line.
    static func progress(of animation: CABasicAnimation, at time: Double) -> CGFloat {
        guard time > 0 else { return 0 }
        guard time < animation.duration else { return 1 }
        guard let spring = animation as? CASpringAnimation, spring.stiffness > 0, spring.mass > 0 else { return CGFloat(time / animation.duration) }
        let omega = (spring.stiffness / spring.mass).squareRoot(), zeta = spring.damping / (2 * (spring.stiffness * spring.mass).squareRoot())
        let left: Double
        if abs(zeta - 1) < 1e-6 {
            left = (1 + omega * time) * exp(-omega * time)
        } else if zeta > 1 {
            let root = omega * (zeta * zeta - 1).squareRoot(), fast = -zeta * omega - root, slow = -zeta * omega + root
            left = (fast * exp(slow * time) - slow * exp(fast * time)) / (fast - slow)
        } else {
            let ring = omega * (1 - zeta * zeta).squareRoot()
            left = exp(-zeta * omega * time) * (cos(ring * time) + zeta * omega / ring * sin(ring * time))
        }
        return CGFloat(1 - left)
    }

    /// `layer`'s frame in its superlayer when each act's animations are `time[act]` seconds into their way (an act not
    /// named: at its start), each on its own spring. An additive animation adds to the model value; another one replaces it.
    static func frame(of layer: CALayer, at time: [String: Double]) -> CGRect {
        var values = [layer.position.x, layer.position.y, layer.bounds.width, layer.bounds.height]
        for key in layer.animationKeys() ?? [] {
            guard let animation = layer.animation(forKey: key) as? CABasicAnimation, let path = animation.keyPath,
                  path.hasPrefix("position") || path.hasPrefix("bounds") else { continue }
            let part = progress(of: animation, at: act(of: key).flatMap { time[$0] } ?? 0)
            let from = numbers(animation.fromValue, of: path), to = numbers(animation.toValue, of: path)
            for index in 0..<4 {
                guard let start = from[index], let end = to[index] else { continue }
                let value = start + (end - start) * part
                values[index] = animation.isAdditive ? values[index] + value : value
            }
        }
        let anchor = layer.anchorPoint
        return CGRect(x: values[0] - anchor.x * values[2], y: values[1] - anchor.y * values[3], width: values[2], height: values[3])
    }

    /// The hole masks on `clip`, in their order (under the clip's rounded mask, when it has one), and the origin of their
    /// coordinates in the clip's.
    static func holeMasks(of clip: CALayer) -> (masks: [PaneHoleMaskLayer], origin: CGPoint) {
        var next = clip.mask, origin = CGPoint(x: -clip.bounds.minX, y: -clip.bounds.minY)
        if let round = next, !(round is PaneHoleMaskLayer) {
            origin = CGPoint(x: origin.x + round.frame.minX, y: origin.y + round.frame.minY)
            next = round.mask
        }
        var masks: [PaneHoleMaskLayer] = []
        while let mask = next as? PaneHoleMaskLayer {
            if masks.isEmpty { origin = CGPoint(x: origin.x + mask.frame.minX, y: origin.y + mask.frame.minY) }
            masks.append(mask)
            next = mask.mask
        }
        return (masks, origin)
    }

    /// Where `host` draws at `mix`: its host's rect as its layer's numbers give it (a size below zero stays below zero),
    /// and the hole of each mask on its clip, in the screen's coordinates (the screen, the host and the clip are
    /// flipped, as their layers are). `shows`: no opacity step of the motion on its layer hides it then (a gate that
    /// holds it back until it has room); a hidden pane draws nothing (``opacity(of:at:)``).
    static func drawn(_ host: PaneHostView, at mix: [String: Double]) -> (rect: CGRect, holes: [CGRect], shows: Bool) {
        guard let layer = host.layer, let clip = host.clipView.layer else { return (.null, [], false) }
        let rect = frame(of: layer, at: mix), place = frame(of: clip, at: mix)
        let (masks, origin) = holeMasks(of: clip)
        let base = CGPoint(x: rect.minX + place.minX + origin.x, y: rect.minY + place.minY + origin.y)
        let holes = masks.compactMap { mask -> CGRect? in
            guard let parts = mask.sublayers, parts.count == 4 else { return nil }
            let edge = parts.map { frame(of: $0, at: mix) }
            let hole = CGRect(x: edge[2].maxX, y: edge[0].maxY, width: edge[3].minX - edge[2].maxX, height: edge[1].minY - edge[0].maxY)
            return hole.offsetBy(dx: base.x, dy: base.y)
        }
        return (rect, holes, opacity(of: layer, at: mix) > 0)
    }

    /// The area of the screen that two or more panes draw at `mix`, and the panes that draw there. A pane that the motion
    /// hides then draws nothing, and one with less than no room is a fault of its own (``picture(on:at:)``).
    static func doubled(on screen: ScreenContentView, at mix: [String: Double]) -> (area: CGFloat, panes: Set<PaneID>) {
        let shown = picture(on: screen, at: mix).drawing
        let edges = shown.values.flatMap { [$0.rect] + $0.holes }
        let columns = Set(edges.flatMap { [$0.minX, $0.maxX] }).sorted(), rows = Set(edges.flatMap { [$0.minY, $0.maxY] }).sorted()
        var area: CGFloat = 0, panes = Set<PaneID>()
        for (left, right) in zip(columns, columns.dropFirst()) where right - left > 0.01 {
            for (top, bottom) in zip(rows, rows.dropFirst()) where bottom - top > 0.01 {
                let middle = CGPoint(x: (left + right) / 2, y: (top + bottom) / 2)
                let drawing = shown.filter { _, at in at.rect.contains(middle) && !at.holes.contains { $0.contains(middle) } }.keys
                guard drawing.count > 1 else { continue }
                area += (right - left) * (bottom - top)
                panes.formUnion(drawing)
            }
        }
        return (area, panes)
    }

    /// The acts in flight on `screen`'s pane hosts, oldest first (`pane.commit.N`, by N).
    static func acts(on screen: ScreenContentView) -> [String] {
        let acts = Set(hosts(of: screen).values.compactMap(\.layer).flatMap { ($0.animationKeys() ?? []).compactMap { Self.act(of: $0) } })
        return acts.sorted { Int($0.split(separator: ".").last ?? "") ?? 0 < Int($1.split(separator: ".").last ?? "") ?? 0 }
    }

    /// Every moment of the motion on `screen`, each display frame from the newest act's start to 0.4 s: the
    /// time of each act in flight then. `ahead`: how many seconds each act before the newest one had gone when the
    /// newest one came (the oldest first; an act not named: none, as the newest one).
    static func moments(on screen: ScreenContentView, ahead: [Double] = []) -> [[String: Double]] {
        let acts = acts(on: screen)
        let heads = acts.indices.map { index in index < acts.count - 1 ? (index < ahead.count ? ahead[index] : 0) : 0 }
        return (0...Int((0.4 / dt).rounded())).map { tick in
            Dictionary(uniqueKeysWithValues: zip(acts, heads).map { act, head in (act, head + Double(tick) * dt) })
        }
    }

    /// Expects one picture at each point at every moment of the acts in flight (``moments(on:ahead:)``): the area that two
    /// panes draw is no more than a hairline along the screen's edges (rounding to the pixel grid), and no pane shows
    /// with less than no room. Returns how many acts were in flight. It also expects the oracle to see two pictures with
    /// the holes taken away, where a pane is under another: else it could not see a fault.
    @discardableResult
    static func expectOnePicture(on screen: ScreenContentView, _ name: String, ahead: [Double] = [], sourceLocation: SourceLocation = #_sourceLocation) -> Int {
        let slack = screen.bounds.width + screen.bounds.height, moments = moments(on: screen, ahead: ahead)
        for moment in moments {
            let double = doubled(on: screen, at: moment)
            let at = moment.sorted { $0.key < $1.key }.map { "\($0.key) at \(Int(($0.value * 1000).rounded())) ms" }
            for (pane, rect) in picture(on: screen, at: moment).roomless.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                Issue.record("\(name): at \(at) a pane shows with less than no room: \(pane.rawValue) at \(rect)", sourceLocation: sourceLocation)
            }
            guard double.area > slack else { continue }
            let rects = double.panes.sorted { $0.rawValue < $1.rawValue }.compactMap { pane in hosts(of: screen)[pane].map { "\(pane.rawValue) \(drawn($0, at: moment).rect)" } }
            Issue.record("\(name): at \(at) \(rects) draw at one place, \(Int(double.area)) pt2 (screen origin \(screen.bounds.origin))",
                         sourceLocation: sourceLocation)
        }
        // The oracle's own proof: with the holes taken away, a pane under others draws where they draw.
        let masked = hosts(of: screen).values.compactMap { host in host.clipView.layer.map { (pane: host.pane, clip: $0, mask: $0.mask) } }
            .filter { !holeMasks(of: $0.clip).masks.isEmpty }
        if !masked.isEmpty {
            for entry in masked { entry.clip.mask = nil }
            let under = Set(masked.map(\.pane))
            let seen = moments.contains { moment in
                let double = doubled(on: screen, at: moment)
                return double.area > slack && !double.panes.isDisjoint(with: under)
            }
            for entry in masked { entry.clip.mask = entry.mask }
            #expect(seen, "\(name): with the holes of \(under.map(\.rawValue).sorted()) taken away no pane over them draws at their place: the oracle can not see a fault",
                    sourceLocation: sourceLocation)
        }
        return acts(on: screen).count
    }

    /// `pane`'s content shows a view that does not ride: a page drawn in its own window, as in the app (``StandInPage``;
    /// a plain view rides). A close where that pane only grows where it is shows it at its new rect at once.
    static func showsAPage(_ pane: PaneID, in harness: Commit.Harness) {
        guard let content = harness.provider.contents[pane] else { return }
        let area = PaneContentAreaView(frame: content.bounds)
        area.autoresizingMask = [.width, .height]
        let page = StandInPage(frame: area.bounds)
        page.autoresizingMask = [.width, .height]
        area.addSubview(page)
        content.addSubview(area)
    }

    /// The panes `ids` in a row, each as wide.
    static func row(_ ids: [PaneID], tag: Int = 0) -> SplitNode {
        guard ids.count > 1 else { return .leaf(ids[0]) }
        return .split(SplitID("q\(tag)"), axis: .horizontal, ratio: 1.0 / Double(ids.count), a: .leaf(ids[0]), b: row(Array(ids.dropFirst()), tag: tag + 1))
    }

    struct Close: CustomTestStringConvertible, Sendable {
        let name: String
        var testDescription: String { name }
    }

    nonisolated static let closes = [Close(name: "the middle of three"), Close(name: "the first of three"), Close(name: "the middle beside a page"),
                                     Close(name: "the middle row of a column beside a column"), Close(name: "a middle column of a strip scrolled to its end")]

    /// The layouts before and after `close`, the pane that it takes out, and the pane whose content shows a page.
    static func layouts(of close: Close) -> (before: [LayoutScreen], after: [LayoutScreen], closed: PaneID, page: PaneID?) {
        switch close.name {
        case "the middle of three": return (Commit.screen(row(["a", "b", "c"])), Commit.screen(row(["a", "c"])), "b", nil)
        case "the first of three": return (Commit.screen(row(["a", "b", "c"])), Commit.screen(row(["b", "c"], tag: 1)), "a", nil)
        case "the middle beside a page": return (Commit.screen(row(["a", "b", "c"])), Commit.screen(row(["a", "c"])), "b", "c")
        case "a middle column of a strip scrolled to its end": return (Commit.strip([1, 2, 3, 4]), Commit.strip([1, 2, 4]), "p3", nil)
        default:
            let rows = SplitNode.split("v1", axis: .vertical, ratio: 1.0 / 3, a: .leaf("a"), b: .split("v2", axis: .vertical, ratio: 0.5, a: .leaf("b"), b: .leaf("c")))
            let left = SplitNode.split("v1", axis: .vertical, ratio: 0.5, a: .leaf("a"), b: .leaf("c"))
            return (Commit.screen(.split("cols", axis: .horizontal, ratio: 0.5, a: rows, b: .leaf("d"))),
                    Commit.screen(.split("cols", axis: .horizontal, ratio: 0.5, a: left, b: .leaf("d"))), "b", nil)
        }
    }

    /// A screen of `before` at rest with the panes' move on.
    static func resting(_ before: [LayoutScreen], focused: PaneID, rows: Bool = false) throws -> (harness: Commit.Harness, screen: ScreenContentView) {
        let harness = Commit.Harness(before, focused: focused, holds: false) { if rows { $0.rowsEnabledOverride = true } }
        var done = false
        defer { if !done { harness.window.closeAfterTest() } }
        // The columns that stay keep their widths (no setting of the Mac the test runs on resizes them).
        harness.model.newColumnWidthModeOverride = .matchCurrent
        movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        done = true
        return (harness, screen)
    }

    /// The daemon's tree `after` comes, and `frames` display frames step.
    static func show(_ after: [LayoutScreen], in harness: Commit.Harness, frames: Int = 1) {
        harness.model.apply(screens: after)
        harness.root.syncWithModel()
        for _ in 0..<frames { _ = harness.root.advanceFrame(dt) }
    }

    /// Steps to the motion's end, then expects every pane of `hosts` with no mask on its clip.
    static func expectNoHoleAtTheEnd(_ harness: Commit.Harness, _ screen: ScreenContentView, _ hosts: [PaneHostView],
                                     sourceLocation: SourceLocation = #_sourceLocation) {
        _ = toTheEnd(harness, screen)
        for host in Array(Self.hosts(of: screen).values) + hosts {
            #expect(host.clipView.layer?.mask == nil, "after the motion's end \(host.pane)'s clip still has a mask", sourceLocation: sourceLocation)
        }
    }

    /// The first frame after a close: the pane that the close took out shows under the panes that take its room, and
    /// at every place of their moves no point shows two panes. The frame that ends the motion hides the pane that left
    /// and takes every hole away.
    @Test(arguments: closes)
    func aClosedPaneShowsOnlyWhereNoPaneOverItIs(_ close: Close) throws {
        let layouts = Self.layouts(of: close), strip = close.name.contains("strip")
        let (harness, screen) = try Self.resting(layouts.before, focused: strip ? "p4" : layouts.closed, rows: strip)
        defer { harness.window.closeAfterTest() }
        if let page = layouts.page { Self.showsAPage(page, in: harness) }
        let closed = try #require(harness.root.context.hosts[layouts.closed], "SETUP: the pane that closes does not show")
        Self.show(layouts.after, in: harness)
        guard Self.inFlight(screen) else {
            // A close that moves a camera shows in one frame (`PaneLayoutCommitTests+Cameras`): the pane that left is
            // gone in that frame, so it shows under no pane.
            #expect(strip && closed.isHidden, "\(close.name) shows in one frame, and the pane that it took out still shows")
            return
        }
        try #require(Self.hosts(of: screen).values.contains { $0 === closed }, "SETUP: the pane that the close took out does not show under the others")
        Self.expectOnePicture(on: screen, close.name)
        Self.expectNoHoleAtTheEnd(harness, screen, [closed])
        #expect(closed.isHidden, "after the motion's end the pane that the close took out still shows")
    }

    /// A close of the last of three panes in equal thirds, with even sizing (the daemon's tree after it has halves):
    /// the first pane shows a page and only grows, from a third to a half, and the middle pane moves from the middle
    /// third to the second half. The first pane's new rect takes room where the middle pane showed. Each point shows
    /// one picture in every frame. Before, the first pane showed at its new rect at once while the middle pane slid
    /// under it: two pictures at one place for most of the close.
    @Test func aCloseWhosePageGrowsWhereAPaneMovesKeepsOnePictureAtEachPoint() throws {
        let (harness, screen) = try Self.resting(Commit.screen(Self.row(["a", "b", "c"])), focused: "a")
        defer { harness.window.closeAfterTest() }
        Self.showsAPage("a", in: harness)
        let rides = harness.provider.contents["a"]?.paneRidesCommitMotion
        try #require(rides == false, "SETUP: the pane with the page rides: \(String(describing: rides))")
        let closed = try #require(harness.root.context.hosts["c"], "SETUP: the pane that closes does not show")
        Self.show(Commit.screen(Self.row(["a", "b"])), in: harness)
        let shown = Self.hosts(of: screen)
        let first = try #require(shown["a"]?.layer?.frame), middle = try #require(shown["b"]?.layer?.frame)
        try #require(abs(first.width - middle.width) < 2, "SETUP: the close does not leave even halves: \(first), \(middle)")
        Self.expectOnePicture(on: screen, "the last of three beside a page")
        _ = Self.toTheEnd(harness, screen)
        #expect(closed.isHidden, "after the close the pane that it took out still shows")
    }

    /// The layouts of two acts back to back (at rest, after the first act, after the second) and the panes they take out.
    static func twoActs(_ acts: String) -> (start: [LayoutScreen], first: [LayoutScreen], second: [LayoutScreen], leaving: [PaneID]) {
        let screen = { (ids: [PaneID]) in Commit.screen(row(ids)) }
        switch acts {
        case "close, then close": return (screen(["a", "b", "c", "d"]), screen(["a", "c", "d"]), screen(["a", "d"]), ["b", "c"])
        case "split, then close": return (screen(["a", "c"]), screen(["a", "b", "c"]), screen(["a", "c"]), ["b"])
        // A split takes no pane out, so its pass hides none (`hideSnapDeparted`): the pane that the close took out stays
        // under the panes that move in the split, which cut it.
        case "close, then split": return (screen(["a", "b", "c"]), screen(["a", "c"]), screen(["a", "d", "c"]), ["b"])
        // A strip, a close, then a new column past the view's edge that the focus shows: the camera moves the panes.
        default: return (Commit.strip([1, 2, 3]), Commit.strip([1, 3]), Commit.strip([1, 3, 4]), ["p2"])
        }
    }

    /// Expects each hole's move of each act to have the spring, the time and the start of that act's move of the pane
    /// that cuts the hole (or of the pane under, for an act that moves only that one): the hole goes with its pane at
    /// each moment, not only at the start and the end. Returns how many moves it compared.
    @discardableResult
    static func expectHolesMoveWithTheirPanes(on screen: ScreenContentView, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) -> Int {
        let shown = Array(hosts(of: screen).values)
        let start = { (move: CAAnimation, layer: CALayer) in move.beginTime == 0 ? 0 : layer.convertTime(move.beginTime, to: nil) }
        var compared = 0
        for host in shown {
            guard let clip = host.clipView.layer, let under = host.layer else { continue }
            for mask in holeMasks(of: clip).masks {
                guard let cutter = shown.first(where: { ObjectIdentifier($0) == mask.cutterID }), let over = cutter.layer else { continue }
                for part in mask.sublayers ?? [] {
                    for key in part.animationKeys() ?? [] {
                        guard let move = part.animation(forKey: key) as? CASpringAnimation, let act = act(of: key) else { continue }
                        let own = { (layer: CALayer) in (layer.animationKeys() ?? []).filter { Self.act(of: $0) == act }.compactMap { layer.animation(forKey: $0) as? CASpringAnimation }.first }
                        guard let pane = own(over) ?? own(under) else {
                            Issue.record("\(name): the hole of \(cutter.pane) in \(host.pane) moves in \(act), and neither pane does", sourceLocation: sourceLocation)
                            continue
                        }
                        let layer = own(over) == nil ? under : over
                        let same = move.mass == pane.mass && move.stiffness == pane.stiffness && move.damping == pane.damping
                            && move.initialVelocity == pane.initialVelocity && abs(move.duration - pane.duration) < 1e-9
                        #expect(same && abs(start(move, part) - start(pane, layer)) < 1e-6,
                                "\(name): the hole of \(cutter.pane) in \(host.pane), \(act): spring \(move.stiffness)/\(move.damping), \(move.duration) s from \(start(move, part)); its pane: \(pane.stiffness)/\(pane.damping), \(pane.duration) s from \(start(pane, layer))",
                                sourceLocation: sourceLocation)
                        compared += 1
                    }
                }
            }
        }
        return compared
    }

    /// Two acts back to back: a second key while the first act's panes move (the second close two frames after the
    /// first; a close in a split's move; a split in a close's move). In the frame that shows the second act, each hole
    /// is where its pane is at every place of both acts' moves (the from values of the masks' animations against the
    /// moves of the panes that cut them, and of the pane under), so no point shows two panes. The frame that ends the
    /// motion takes every hole away.
    ///
    /// Each hole's move has its pane's spring and start (``expectHolesMoveWithTheirPanes(on:_:sourceLocation:)``): the
    /// second act reuses the first act's masks and adds its moves in the transaction of its panes' moves.
    ///
    /// A split that moves the camera (a new column past the view's edge): the camera moves the panes through their
    /// places on each frame, but not the pane that the close took out, which is in no layout. That pane hides in the
    /// frame that shows the split, and stays hidden in the frames after it: no hole lags the pane over it.
    @Test(arguments: ["close, then close", "split, then close", "close, then split", "close, then a new column that the camera shows"])
    func aSecondActInTheMotionKeepsOnePictureAtEachPoint(_ acts: String) throws {
        let (start, first, second, leaving) = Self.twoActs(acts), camera = acts.contains("camera")
        let (harness, screen) = try Self.resting(start, focused: camera ? "p1" : "a", rows: camera)
        defer { harness.window.closeAfterTest() }
        Self.show(first, in: harness, frames: 2)
        try #require(Self.inFlight(screen), "SETUP: the first act shows in one frame")
        let gone = leaving.compactMap { Self.hosts(of: screen)[$0] ?? harness.root.context.hosts[$0] }
        try #require(gone.count == leaving.count && gone.allSatisfy { !$0.isHidden }, "SETUP: a pane that the first act took out does not show under the others")
        if camera {
            harness.model.apply(screens: second)
            // The focus goes to the new column, as the key that makes it moves it: the camera starts to show it.
            harness.model.focus("p4", notify: false)
            harness.root.syncWithModel()
            for _ in 0..<3 { _ = harness.root.advanceFrame(Self.dt) }
            try #require(Self.inFlight(screen) && screen.hasMotion, "SETUP: the new column shows in one frame, or no camera moves")
            #expect(gone.allSatisfy { $0.isHidden }, "three frames into a split that moves the camera, the pane that the close took out still shows: its holes lag the camera")
            Self.expectOnePicture(on: screen, acts, ahead: [2 * Self.dt])
            // The new column starts on the drawn edge of the column that still slides from the close: with less than no
            // room, which its gate hides.
            Self.expectNoRoomWithoutTheGate(of: "p4", on: screen, acts, ahead: [2 * Self.dt])
            Self.expectNoHoleAtTheEnd(harness, screen, gone)
            return
        }
        Self.show(second, in: harness)
        try #require(Self.inFlight(screen), "SETUP: the second act ends the motion")
        let shown = Self.hosts(of: screen).values
        // A split takes no pane out: its pass hides none, so the pane that the close took out still shows.
        try #require(gone.allSatisfy { host in !host.isHidden && shown.contains { $0 === host } },
                     "SETUP: a pane that a close took out does not show under the others (hidden: \(gone.map(\.isHidden)))")
        // The first act had two frames of its move when the second one came (`show(first, in:frames:)`).
        let read = Self.expectOnePicture(on: screen, acts, ahead: [2 * Self.dt])
        #expect(read >= 2, "SETUP: \(read) act in flight: the two acts' moves are not both in flight")
        #expect(Self.expectHolesMoveWithTheirPanes(on: screen, acts) > 0, "SETUP: no hole moves")
        Self.expectNoHoleAtTheEnd(harness, screen, gone)
    }

    /// A zoom and an unzoom keep one picture at each point, as before: the zoom's covered panes and the unzoom's others
    /// show only outside the one pane that moves over them.
    @Test func aZoomAndAnUnzoomKeepOnePictureAtEachPoint() throws {
        let zoom = try Self.zooming(frames: 1)
        defer { zoom.harness.window.closeAfterTest() }
        try #require(Self.inFlight(zoom.screen), "SETUP: the zoom shows in one frame")
        Self.expectOnePicture(on: zoom.screen, "zoom")
        let unzoom = try Self.unzooming(frames: 1)
        defer { unzoom.zoom.harness.window.closeAfterTest() }
        try #require(Self.inFlight(unzoom.zoom.screen), "SETUP: the unzoom shows in one frame")
        Self.expectOnePicture(on: unzoom.zoom.screen, "unzoom")
    }
}
