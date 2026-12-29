import AppKit
@testable import CmuxNextSidebar
import QuartzCore
import Testing

@MainActor @Suite("DragLiftView and SidebarUpdateToggle layout caches")
struct DragLiftAndUpdateToggleCacheTests {
    @Test("DragLiftView reuses shadowPath and stacked peek mask CAShapeLayer across repeated layouts")
    func reusesShadowPathAndPeekMasks() throws {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 32))
        let lift = DragLiftView(content: content, count: 3, material: .opaque, surface: false)
        lift.frame = NSRect(x: 0, y: 0, width: 220, height: 32)
        lift.layoutSubtreeIfNeeded()

        let firstShadow = try #require(lift.layer?.shadowPath)
        let firstBack = try #require(lift.stack.first)
        let firstMask = try #require(firstBack.layer?.mask as? CAShapeLayer)
        let firstMaskPath = try #require(firstMask.path)

        lift.needsLayout = true
        lift.layoutSubtreeIfNeeded()
        #expect(lift.layer?.shadowPath === firstShadow)
        #expect(firstBack.layer?.mask === firstMask)
        #expect(firstMask.path === firstMaskPath)

        lift.frame = NSRect(x: 0, y: 0, width: 260, height: 32)
        lift.layoutSubtreeIfNeeded()
        #expect(lift.layer?.shadowPath !== firstShadow)
        #expect(firstBack.layer?.mask === firstMask)
        #expect(firstMask.path !== firstMaskPath)
    }

    @Test("SidebarUpdateToggle reuses checkbox checkmark image across repeated layouts")
    func reusesCheckboxMarkImage() throws {
        let toggle = SidebarUpdateToggle(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        toggle.fixedLook = .checkbox
        toggle.configure(title: "Automatic Updates", isOn: true, animated: false)
        toggle.layoutSubtreeIfNeeded()

        let firstImage = try #require(toggle.mark.image)
        toggle.needsLayout = true
        toggle.layoutSubtreeIfNeeded()
        #expect(toggle.mark.image === firstImage)
    }
}
