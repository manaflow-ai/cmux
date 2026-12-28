import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The footer's Cloud v1 button with the Live toggle off (its default): what follows it on the line starts after it.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarCloudButtonTests {
    @Test func theSpacesAndTheMarkStartAfterTheCloudButton() async throws {
        _ = NSApplication.shared
        let design = DesignSettings.shared, saved = design.sidebarSections
        defer { design.sidebarSections = saved }
        design.sidebarSections = .defaults
        design.sidebarSections.showLiveToggle = false
        design.sidebarSections.noFade = false
        let sidebar = SidebarView(model: SidebarModel(), design: design)
        sidebar.spacesPosition = .bottom
        sidebar.frame = NSRect(x: 0, y: 0, width: Metrics.sidebarWidth, height: 600)
        let window = NSWindow(contentRect: sidebar.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        defer { window.close() }
        let mark = NSTextField(labelWithString: "DEV 0000000")
        sidebar.liveModeBadge = mark
        window.orderFrontRegardless()
        sidebar.cloudV1.offer(while: { true }, onPress: {})
        for _ in 0..<1000 where !sidebar.cloudV1.isAvailable { await Task.yield() }
        try #require(sidebar.cloudV1.isAvailable)
        sidebar.renderNow()
        sidebar.needsLayout = true
        sidebar.layoutSubtreeIfNeeded()

        let cloud = sidebar.cloudV1.button
        #expect(!cloud.isHidden && cloud.frame.width > 0)
        #expect(mark.frame.width > 0)
        #expect(mark.frame.minX >= cloud.frame.maxX, "the mark \(mark.frame) covers Cloud v1 \(cloud.frame)")

        // Without a mark (a release build) the spaces' strip starts after the button too.
        mark.isHidden = true
        sidebar.needsLayout = true
        sidebar.layoutSubtreeIfNeeded()
        let bar = sidebar.profileBar
        let start = sidebar.convert(NSPoint(x: bar.leadingInset ?? 0, y: 0), from: bar).x
        #expect(start >= cloud.frame.maxX, "the spaces start at \(start), under Cloud v1 \(cloud.frame)")
    }
}
