import AppKit
@testable import CmuxNextTabs
import Testing

@MainActor @Suite("PaneTypeMenuButton layout cache")
struct PaneTypeMenuButtonCacheTests {
    @Test("repeated layout reuses chevron CGPath and invalidates on bounds, style, or inline change")
    func reusesChevronPathAcrossRepeatedLayouts() throws {
        let button = PaneTypeMenuButton(frame: NSRect(x: 0, y: 0, width: 18, height: 24))
        button.style = .split
        button.layoutSubtreeIfNeeded()
        let firstPath = try #require(button.chevronLayer.path)

        button.needsLayout = true
        button.layoutSubtreeIfNeeded()
        let secondPath = try #require(button.chevronLayer.path)
        #expect(secondPath === firstPath)

        button.frame = NSRect(x: 0, y: 0, width: 22, height: 24)
        button.layoutSubtreeIfNeeded()
        let resizedPath = try #require(button.chevronLayer.path)
        #expect(resizedPath !== firstPath)

        button.inline = true
        button.layoutSubtreeIfNeeded()
        let inlinePath = try #require(button.chevronLayer.path)
        #expect(inlinePath !== resizedPath)

        button.style = .circles
        button.layoutSubtreeIfNeeded()
        let circlesPath = try #require(button.chevronLayer.path)
        #expect(circlesPath !== inlinePath)
    }
}
