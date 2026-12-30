import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite("SpaceComposerControls layout cache")
struct SpaceComposerControlsCacheTests {
    @Test("SpaceComposerArt shares immutable plus CGPath across layouts and resizes")
    func sharesPlusPathAcrossLayoutsAndResizes() throws {
        let art = SpaceComposerArt(frame: NSRect(origin: .zero, size: SpaceComposerArt.size))
        art.layoutSubtreeIfNeeded()
        let firstPath = try #require(art.glyph.path)

        art.needsLayout = true
        art.layoutSubtreeIfNeeded()
        #expect(art.glyph.path === firstPath)

        art.frame = NSRect(x: 0, y: 0, width: 92, height: 60)
        art.layoutSubtreeIfNeeded()
        #expect(art.glyph.path === firstPath)
    }

    @Test("SpaceComposerButton reuses label font across repeated layouts and updates frame on resize")
    func cachesLabelMetricsAcrossRepeatedLayouts() throws {
        let button = SpaceComposerButton(style: .primary, title: "Create Space")
        button.frame = NSRect(x: 0, y: 0, width: 140, height: 34)
        button.layoutSubtreeIfNeeded()
        let firstFont = try #require(button.label.font)
        let firstFrame = button.label.frame
        #expect(firstFrame.width == 140)
        #expect(firstFrame.height > 0)

        button.needsLayout = true
        button.layoutSubtreeIfNeeded()
        #expect(button.label.font === firstFont)
        #expect(button.label.frame == firstFrame)

        button.frame = NSRect(x: 0, y: 0, width: 200, height: 34)
        button.layoutSubtreeIfNeeded()
        #expect(button.label.frame.width == 200)
        #expect(button.label.frame.height == firstFrame.height)
    }
}
