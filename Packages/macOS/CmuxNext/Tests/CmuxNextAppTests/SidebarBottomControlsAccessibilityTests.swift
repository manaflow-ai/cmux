import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxTheme
import Testing

/// The replacement bottom-left controls must not leave the invisible legacy profile row in VoiceOver's tree.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarBottomControlsAccessibilityTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func hiddenLegacyProfileRowLeavesAccessibilityTreeAndRestores() async throws {
        _ = NSApplication.shared
        let previousMotion = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = previousMotion }

        TunableStore.shared.register(SidebarTunables.all)
        TunableStore.shared.activate(file: nil)
        let before = TunableStore.shared.override(SidebarTunables.bottomControls.key)
        TunableStore.shared.set(SidebarTunables.bottomControls.key, .choice(SidebarBottomControlsVariant.largeTargets.rawValue))
        defer { TunableStore.shared.set(SidebarTunables.bottomControls.key, before) }

        let width: CGFloat = 280, height: CGFloat = 300
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        root.wantsLayer = true
        root.appearance = window.appearance
        window.contentView = root

        let input = try AANestedGroupsGalleryTests.input("Soft Blue Light")
        _ = ThemeScope.app.store.apply(input)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("Soft Blue Light"), input: input, animated: false)
        scope.root(root)

        let model = SidebarModel(sections: AASidebarLookGalleryTests.sections())
        model.expanded = true
        model.profileAvatar = SidebarAvatar(name: "Lawrence", color: .blue)
        model.profiles = (0..<3).map { SidebarProfile(id: ProfileKey("space\($0)"), name: "Space \($0)") }
        let design = DesignSettings()
        design.sidebarSections.density = .comfortable
        let sidebar = SidebarView(model: model, design: design)
        sidebar.frame = root.bounds
        root.addSubview(sidebar)
        window.orderFrontRegardless()

        for _ in 0..<20 {
            sidebar.renderNow()
            sidebar.needsLayout = true
            sidebar.layoutSubtreeIfNeeded()
            if sidebar.footerBand.profileControl != nil { break }
            await Task.yield()
        }
        for _ in 0..<2 {
            sidebar.needsLayout = true
            sidebar.layoutSubtreeIfNeeded()
        }

        let legacy = try #require(sidebar.footerBand.profileControl?.view)
        #expect(legacy.alphaValue == 0)
        #expect(!legacy.isAccessibilityElement())
        #expect(sidebar.bottomControls.avatarButton.isAccessibilityElement())

        TunableStore.shared.set(SidebarTunables.bottomControls.key, .choice(SidebarBottomControlsVariant.standard.rawValue))
        sidebar.renderNow()
        sidebar.needsLayout = true
        sidebar.layoutSubtreeIfNeeded()

        #expect(legacy.alphaValue == 1)
        #expect(legacy.isAccessibilityElement())
    }
}
