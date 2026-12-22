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
        let before = try #require(await frame(mounted), "no Metal frame")
        mounted.scope.setOverride(try #require(ThemeSpec("Metal Sand")), input: Self.sand, animated: false)
        let after = try #require(await frame(mounted), "no Metal frame")
        let fresh = try #require(await freshFrame(mounted), "no fresh Metal frame")
        #expect(after != before, "the Metal rows kept the old palette")
        #expect(after == fresh, "the Metal rows after the change differ from a list drawn fresh in the new palette")
    }

    @Test func anAccentChangeRedrawsTheSelectedRowAsAFreshList() async throws {
        var red = Self.paper, blue = Self.paper
        red.accentColor = ThemeRGB(hex: 0xD03030)
        blue.accentColor = ThemeRGB(hex: 0x2060E0)
        let mounted = try await mount(red)
        defer { close(mounted) }
        let before = try #require(await frame(mounted), "no Metal frame")
        mounted.scope.setOverride(try #require(ThemeSpec("Metal Blue")), input: blue, animated: false)
        let after = try #require(await frame(mounted), "no Metal frame")
        let fresh = try #require(await freshFrame(mounted), "no fresh Metal frame")
        #expect(after != before, "the Metal rows kept the old accent")
        #expect(after == fresh, "the Metal rows after the accent change differ from a list drawn fresh with it")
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
    @Test func aBlendedThemeChangeBlendsTheShownRowsAsInTodaysList() async throws {
        let old = try await blends(metal: false)
        let metal = try await blends(metal: true)
        print("METALTHEMEBLEND old=\(old) metal=\(metal)")
        try #require(!old.isEmpty, "today's list blended no row here (no blend on this Mac): the test would say nothing")
        #expect(metal == old, "the rows blended with the Metal list on, \(metal.count), are not today's list's, \(old.count)")
    }

    // MARK: Helpers

    /// The workspace rows in the clip whose shown view runs a color blend after an animated palette change.
    private func blends(metal on: Bool) async throws -> Set<SidebarRowKey> {
        let mounted = try await mount(Self.paper, metal: on)
        defer { close(mounted) }
        mounted.scope.setOverride(try #require(ThemeSpec("Metal Sand Blend")), input: Self.sand, animated: true)
        await settle(mounted.subject)
        let list = mounted.subject.list
        let clip = try #require(list.enclosingScrollView?.contentView.bounds, "the list has no clip")
        return Set(list.rowViews.filter { key, view in
            guard case .workspace = key, view.layer?.isHidden == false, !view.isHidden,
                  let row = list.displayed.row(for: key), list.frame(for: row).intersects(clip) else { return false }
            return Self.hasBlend(view.layer)
        }.keys)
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

    /// The Metal list's frame now, after a few turns, as premultiplied RGBA bytes.
    private func frame(_ mounted: Mounted) async -> [UInt8]? {
        for _ in 0..<4 { await settle(mounted.subject) }
        guard let metal = mounted.subject.list.metal, let image = metal.view.surface.renderImage() else { return nil }
        return Self.bytes(image)
    }

    /// The frame of a Metal list attached anew to the same list, which draws every row from nothing.
    private func freshFrame(_ mounted: Mounted) async -> [UInt8]? {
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
