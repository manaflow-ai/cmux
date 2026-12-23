import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxTheme
import Metal
import QuartzCore
import Testing

/// A theme change reaches the Metal list's rows as it reaches today's row views (`ThemeRepaint`), and the window's key
/// state, which no row view reads, changes nothing.
///
/// Regression (verifier-1, item 10): the Metal list kept each row's drawing by inputs that hold no theme, so a palette or
/// accent change with the same light or dark appearance kept every row in the old colors, and a blended change snapped.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalThemeTests {
    private struct Mounted {
        let subject: SidebarListBenchSubject
        let scope: ThemeScope
        let selected: SidebarRowKey
    }

    private static let paper = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x1D1D1F))
    private static let sand = ThemeInput(background: ThemeRGB(hex: 0xF2E8D5), foreground: ThemeRGB(hex: 0x3A2A18))

    @Test func aPaletteChangeRedrawsEveryRowAsAFreshList() async throws {
        let mounted = try await mount(Self.paper)
        defer { close(mounted) }
        let before = try await soundFrame(mounted)
        let resting = Self.restingTemplates(mounted)
        mounted.scope.setOverride(try #require(ThemeSpec("Metal Sand")), input: Self.sand, animated: false)
        let after = try #require(await stillFrame(mounted), "no Metal frame")
        let fresh = try #require(await freshFrame(mounted), "no fresh Metal frame")
        #expect(after != before, "the Metal rows kept the old palette")
        #expect(after == fresh, "the Metal rows after the change differ from a list drawn fresh in the new palette (templates resting at the change \(resting)): \(differences(after, fresh, mounted, before: before))")
    }

    @Test func anAccentChangeRedrawsTheSelectedRowAsAFreshList() async throws {
        var red = Self.paper, blue = Self.paper
        red.accentColor = ThemeRGB(hex: 0xD03030)
        blue.accentColor = ThemeRGB(hex: 0x2060E0)
        let mounted = try await mount(red)
        defer { close(mounted) }
        let before = try await soundFrame(mounted)
        mounted.scope.setOverride(try #require(ThemeSpec("Metal Blue")), input: blue, animated: false)
        let after = try #require(await stillFrame(mounted), "no Metal frame")
        let fresh = try #require(await freshFrame(mounted), "no fresh Metal frame")
        #expect(after != before, "the Metal rows kept the old accent")
        #expect(after == fresh, "the Metal rows after the accent change differ from a list drawn fresh with it: \(differences(after, fresh, mounted, before: before))")
    }

    /// No row view reads its window's key state (today's list draws the same in a key window and another), so neither
    /// does a Metal row.
    @Test func theWindowsKeyStateChangesNoRow() async throws {
        let mounted = try await mount(Self.paper)
        defer { close(mounted) }
        let metal = try #require(mounted.subject.list.metal)
        let key = try #require(await frame(mounted), "no Metal frame")
        metal.view.engine.isInactive = !metal.view.engine.isInactive
        let other = try #require(await frame(mounted), "no Metal frame")
        #expect(other == key, "a Metal row drew differently with the window's key state changed")
    }

    /// A blended theme change blends on the rows' shown views as on today's: the Metal list's rows turn live and their
    /// own views take the blends their templates ran.
    @Test(.enabled(if: NSScreen.main != nil, "a theme change blends only on a screen: run on a GUI host")) func aBlendedThemeChangeBlendsTheShownRowsAsInTodaysList() async throws {
        let (old, where_) = try await blends(metal: false)
        let (metal, _) = try await blends(metal: true)
        print("METALTHEMEBLEND old=\(old) metal=\(metal) \(where_)")
        try #require(!old.isEmpty, "today's list blended no row here (\(where_)): the test would say nothing")
        #expect(metal == old, "the rows blended with the Metal list on, \(metal.count), are not today's list's, \(old.count)")
    }

    // MARK: Helpers

    /// The workspace rows in the clip whose shown view runs a color blend after an animated palette change.
    private func blends(metal on: Bool) async throws -> (Set<SidebarRowKey>, String) {
        // Colors change at once until the config's first colors reached the windows (`ColorTransition.current`): as at
        // launch, a test process has had none, so the app's colors are applied once, unchanged.
        let store = ThemeScope.app.store
        _ = store.apply(store.configInput)
        try #require(!ColorTransition.current.isInstant, "color changes are instant here (motion off): the test would say nothing")
        let mounted = try await mount(Self.paper, metal: on)
        defer { close(mounted) }
        // A repaint blends only in a window WindowServer reports visible (`ThemeRepaint.isOnScreen`).
        try #require(mounted.subject.hostView.window?.occlusionState.contains(.visible) == true,
                     "the bench window is not visible here (occluded or a locked session): no row blends, in today's list either")
        mounted.scope.setOverride(try #require(ThemeSpec("Metal Sand Blend")), input: Self.sand, animated: true)
        let blendedNow = Self.blendCount(mounted.subject.hostView.layer)
        await settle(mounted.subject)
        let list = mounted.subject.list
        let clip = try #require(list.enclosingScrollView?.contentView.bounds, "the list has no clip")
        let rows = Set(list.rowViews.filter { key, view in
            guard case .workspace = key, view.layer?.isHidden == false, !view.isHidden,
                  let row = list.displayed.row(for: key), list.frame(for: row).intersects(clip) else { return false }
            return Self.hasBlend(view.layer)
        }.keys)
        let window = list.window
        let where_ = "blend \(ColorTransition.current.seconds) s, window visible \(window?.isVisible == true), "
            + "occlusion visible \(window?.occlusionState.contains(.visible) == true), layers blending at the change "
            + "\(blendedNow), after a turn \(Self.blendCount(mounted.subject.hostView.layer))"
        return (rows, where_)
    }

    /// The layers under `layer` running a theme color blend.
    private static func blendCount(_ layer: CALayer?) -> Int {
        guard let layer else { return 0 }
        let own = layer.animationKeys()?.contains { $0.hasPrefix(SidebarMetalList.colorBlendPrefix) } == true ? 1 : 0
        return own + (layer.sublayers ?? []).reduce(0) { $0 + blendCount($1) }
    }

    private static func hasBlend(_ layer: CALayer?) -> Bool {
        guard let layer else { return false }
        if layer.animationKeys()?.contains(where: { $0.hasPrefix(SidebarMetalList.colorBlendPrefix) }) == true { return true }
        return layer.sublayers?.contains { hasBlend($0) } == true
    }

    private func mount(_ input: ThemeInput, metal on: Bool = true) async throws -> Mounted {
        Motion.reduceMotionOverride = false
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        let scope = ThemeScope(level: .room)
        scope.setOverride(try #require(ThemeSpec("Metal Paper")), input: input, animated: false)
        scope.root(subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(subject.list, on)
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        let id = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(1).first?.id, "no workspace on screen")
        subject.model.click(WorkspaceID(id))
        subject.list.reload(animated: false)
        subject.list.setHovered(nil)
        for _ in 0..<4 { await settle(subject) }
        return Mounted(subject: subject, scope: scope, selected: .workspace(WorkspaceID(id)))
    }

    private func close(_ mounted: Mounted) {
        mounted.subject.hostView.window?.close()
        SidebarMetalList.force(mounted.subject.list, false)
        Motion.reduceMotionOverride = nil
    }

    /// A Metal frame drawn as the frame of a list attached anew with nothing changed: the check that a fresh list is a
    /// sound oracle here (no state of the kept list, a live row or a hover, shows in one frame and not the other).
    private func soundFrame(_ mounted: Mounted) async throws -> Frame {
        let kept = try #require(await frame(mounted), "no Metal frame")
        let fresh = try #require(await freshFrame(mounted), "no fresh Metal frame")
        try #require(kept == fresh, "a list attached anew draws differently with nothing changed: \(differences(kept, fresh, mounted))")
        return fresh
    }

    /// The Metal list's frame once the list says no row's own motion runs: a status mark answers a color change with a
    /// short transition of its own (a failed mark, a group's summary), which a list attached anew does not run. A row
    /// in such a transition is live until its end (`liveEnds`), and the list draws it again when it ends: the frame
    /// compares once no row has an end to wait for. The turn cap only stops a list that never settles.
    private func stillFrame(_ mounted: Mounted) async -> Frame? {
        guard let metal = mounted.subject.list.metal else { return nil }
        var turns = 0
        repeat {
            await settle(mounted.subject)
            turns += 1
        } while turns < 4 || (!metal.liveEnds.isEmpty && turns < 400)
        return await frame(mounted)
    }

    /// The rows whose template rests hidden while their own view draws them (`ownViewKeepsLive`).
    private static func restingTemplates(_ mounted: Mounted) -> [String] {
        guard let metal = mounted.subject.list.metal else { return [] }
        return mounted.subject.list.displayed.rows.compactMap { row in
            metal.templates.existing(row.key)?.isHidden == true ? "\(row.key)" : nil
        }
    }

    /// A Metal frame: premultiplied RGBA bytes, `width` pixels a line.
    private struct Frame: Equatable {
        let bytes: [UInt8]
        let width: Int
    }

    /// The Metal list's frame now, after a few turns.
    private func frame(_ mounted: Mounted) async -> Frame? {
        for _ in 0..<4 { await settle(mounted.subject) }
        guard let metal = mounted.subject.list.metal, let image = metal.view.surface.renderImage(),
              let bytes = Self.bytes(image) else { return nil }
        return Frame(bytes: bytes, width: image.width)
    }

    /// Where two frames differ: how many pixels, and the rows (and live rows) at the lines they differ on.
    private func differences(_ a: Frame, _ b: Frame, _ mounted: Mounted, before: Frame? = nil) -> String {
        guard a.width == b.width, a.bytes.count == b.bytes.count, a.width > 0 else {
            return "sizes \(a.width)x\(a.bytes.count / max(a.width * 4, 1)) and \(b.width)x\(b.bytes.count / max(b.width * 4, 1))"
        }
        var pixels = 0
        var lines = IndexSet()
        var samples: [String] = []
        func rgba(_ frame: Frame?, _ index: Int) -> String {
            guard let frame, index + 4 <= frame.bytes.count else { return "-" }
            return frame.bytes[index..<index + 4].map { String($0) }.joined(separator: ",")
        }
        for index in stride(from: 0, to: a.bytes.count, by: 4) where a.bytes[index..<index + 4] != b.bytes[index..<index + 4] {
            pixels += 1
            lines.insert(index / 4 / a.width)
            if samples.count < 10 {
                samples.append("(\(index / 4 % a.width),\(index / 4 / a.width)) \(rgba(a, index)) vs \(rgba(b, index)) before \(rgba(before, index))")
            }
        }
        let list = mounted.subject.list
        let scale = list.window?.backingScaleFactor ?? 2
        let clip = list.enclosingScrollView?.contentView.bounds ?? .zero
        let rows = list.displayed.rows.filter { row in
            let frame = list.frame(for: row).offsetBy(dx: 0, dy: -clip.minY)
            let span = Int(frame.minY * scale)..<Int(frame.maxY * scale) + 1
            return lines.rangeView.contains { $0.overlaps(span) }
        }.map { "\($0.key)" }
        let live = list.metal.map { metal in
            metal.liveRows.map { "\($0)\(metal.liveEnds[$0] == nil ? "" : " ends")\(metal.drawnByMetal.contains($0) ? " here" : "")" }.sorted()
        } ?? []
        return "\(pixels) pixels on lines \(Array(lines.rangeView.prefix(12))), rows \(rows), live \(live), samples \(samples)"
    }

    /// The frame of a Metal list attached anew to the same list, which draws every row from nothing.
    private func freshFrame(_ mounted: Mounted) async -> Frame? {
        SidebarMetalList.force(mounted.subject.list, false)
        SidebarMetalList.force(mounted.subject.list, true)
        return await frame(mounted)
    }

    private static func bytes(_ image: CGImage) -> [UInt8]? {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? bytes : nil
    }

    private static func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    /// One turn of the app, the main queue drained, and the Metal list flushed and drawn.
    private func settle(_ subject: SidebarListBenchSubject) async {
        SidebarMetalPinTests.show(subject)
        Self.spin(0.02)
        try? await Task.sleep(for: .milliseconds(10))
        guard let metal = subject.list.metal else { return }
        metal.flush()
        metal.view.engine.advance(to: CACurrentMediaTime())
        _ = metal.view.surface.renderImage()
        metal.flush()
    }
}
