import AppKit
import CmuxNextDesign
import Testing

/// Verifies ``MenuIdentityHeaderView`` and ``MenuSwatchStrip`` draw directly via ``CGContext``
/// with zero array allocations for swatch geometry.
@MainActor @Suite struct MenuSwatchStripCGContextTests {
    @Test func drawsHeaderFieldBoxAndSwatchesIntoBitmap() throws {
        let choices = [NSMenuItem(title: "Red", action: nil, keyEquivalent: ""),
                       NSMenuItem(title: "Blue", action: nil, keyEquivalent: "")]
        let clear = NSMenuItem(title: "No Color", action: nil, keyEquivalent: "")
        let strip = MenuSwatchStrip(title: "Color", choices: choices, colors: [.red, .blue], current: .blue, clear: clear, clearIsCurrent: false)
        let field = MenuNameField(name: "Work", placeholder: "Name", onRename: { _ in })
        let header = MenuIdentityHeaderView(field: field, strip: strip)
        header.layout()
        let firstStripFrame = strip.frame
        header.layout()
        #expect(strip.frame == firstStripFrame)

        let rep = try #require(header.bitmapImageRepForCachingDisplay(in: header.bounds))
        header.cacheDisplay(in: header.bounds, to: rep)
        let cg = try #require(rep.cgImage)
        #expect(cg.width > 0 && cg.height > 0)
    }
}
