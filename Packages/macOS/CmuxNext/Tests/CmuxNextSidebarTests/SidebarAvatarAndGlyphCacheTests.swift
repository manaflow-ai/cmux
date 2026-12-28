import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// Caches CoreText/CoreUI lookups on ``SidebarAvatarView``, ``WorkspaceRowView``, and
/// ``GroupHeaderRowView`` instances without introducing global mutable statics.
@MainActor @Suite struct SidebarAvatarAndGlyphCacheTests {
    private static func render(_ view: NSView) throws {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }

    @Test func sidebarAvatarCachesInitialInkMidXAcrossRepaintsAndInvalidatesOnChange() throws {
        let view = SidebarAvatarView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        var measured: [String] = []
        view.measureInitialInkMidX = { initial, font in
            measured.append("\(initial)@\(Int(font.pointSize))")
            return CGFloat(initial.count) * 4
        }

        view.avatar = SidebarAvatar(name: "Leo")
        try Self.render(view)
        try Self.render(view)
        view.isStrong = true
        try Self.render(view)
        #expect(measured.count == 1)
        #expect(measured[0].hasPrefix("L@"))

        view.avatar = SidebarAvatar.account(name: "Ada Lovelace")
        try Self.render(view)
        try Self.render(view)
        #expect(measured.count == 2)
        #expect(measured[1].hasPrefix("AL@"))
    }

    @Test func workspaceRowCachesAgentIconSymbolsAndResolvesMarkAndFallbackInOnePass() throws {
        let row = WorkspaceRowView(key: .workspace(WorkspaceID("w1")))
        var lookups: [String] = []
        var allowSparkles = false
        row.agentIconSymbolCache.resolve = { name, side in
            lookups.append("\(name)@\(Int(side))")
            if name == "sparkles", !allowSparkles { return nil }
            return NSImage(size: NSSize(width: side, height: side))
        }

        let ws = SidebarWorkspace(id: WorkspaceID("w1"), title: "Agent", kind: .harness, agentIcon: .symbol("terminal"))
        let first = row.agentIconSymbolCache.resolveAgentMark(ws, variant: .replacesStatus, placeholder: false)
        let second = row.agentIconSymbolCache.resolveAgentMark(ws, variant: .replacesStatus, placeholder: false)
        let firstImage = try #require(first.image)
        let secondImage = try #require(second.image)
        #expect(ObjectIdentifier(firstImage) == ObjectIdentifier(secondImage))
        #expect(first.fallbackColor == nil)
        #expect(lookups.count == 1)

        // Distinct symbol side invalidates cache cleanly.
        let rawThird = row.agentIconSymbolCache.iconImage(.symbol("terminal"), side: SidebarStyle.statusGlyphSize + 6)
        let thirdImage = try #require(rawThird)
        #expect(ObjectIdentifier(thirdImage) != ObjectIdentifier(firstImage))
        #expect(lookups.count == 2)

        // Nil misses are not cached and fall back to stable agent color once per resolve.
        let missing = SidebarWorkspace(id: WorkspaceID("w2"), title: "Missing", kind: .harness, agentIcon: .symbol("sparkles"))
        let missResult = row.agentIconSymbolCache.resolveAgentMark(missing, variant: .replacesStatus, placeholder: false)
        #expect(missResult.fallbackColor != nil)
        allowSparkles = true
        let hit1 = row.agentIconSymbolCache.resolveAgentMark(missing, variant: .replacesStatus, placeholder: false)
        let hit2 = row.agentIconSymbolCache.resolveAgentMark(missing, variant: .replacesStatus, placeholder: false)
        #expect(hit1.fallbackColor == nil)
        let h1 = try #require(hit1.image)
        let h2 = try #require(hit2.image)
        #expect(ObjectIdentifier(h1) == ObjectIdentifier(h2))
        #expect(lookups.count == 4)
    }

    @Test func groupHeaderCachesLabelTextWidthAndInvalidatesOnTextOrFontChange() {
        let header = GroupHeaderRowView(key: .group(GroupID("g1")))
        var measured: [String] = []
        header.measureLabelTextWidth = { text, font in
            measured.append("\(text)@\(Int(font.pointSize))")
            return CGFloat(text.count) * 8
        }

        header.name.font = NSFont.systemFont(ofSize: 12)
        header.name.stringValue = "Frontend"
        let w1 = header.titleIntrinsicWidth
        let w2 = header.titleIntrinsicWidth
        #expect(w1 == w2)
        #expect(measured == ["Frontend@12"])

        header.name.font = NSFont.systemFont(ofSize: 15)
        _ = header.titleIntrinsicWidth
        header.name.stringValue = "Backend"
        _ = header.titleIntrinsicWidth
        #expect(measured == ["Frontend@12", "Frontend@15", "Backend@15"])
    }
}
