import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSidebar
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Probe, never merged: a tab's close mark beside a sidebar row's, at two densities. `PROBE_OLD=1` draws the old size.
@MainActor @Suite(.serialized, .closesItsWindows) struct CloseMarkShotsProbeTests {
    @Test(arguments: [DensityPreset.ultraCompact, .compact, .cozy], [true, false]) func shots(_ preset: DensityPreset, old: Bool) throws {
        setenv("PROBE_OLD", old ? "1" : "0", 1)
        defer { unsetenv("PROBE_OLD") }
        let design = DesignSettings.shared
        let before = design.densityTokens
        defer { design.densityTokens = before }
        design.densityTokens = preset.tokens
        let out = AANestedGroupsGalleryTests.packageRoot.appending(path: ".build/close-mark-shots")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for dark in [true, false] {
            let scene = try AALookProportionsGalleryTests.scene(dark: dark)
            defer { scene.window.close() }
            let list = scene.list
            let rows = list.displayed.rows.filter { if case .workspace = $0.key { true } else { false } }
            let row = try #require(rows.first)
            list.setHovered(row.key)
            let strip = try #require(scene.root.subviews.compactMap { $0 as? TabStripView }.first)
            strip.setHovered(TabID("tab1"))
            scene.root.layoutSubtreeIfNeeded()
            strip.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            let name = "\(preset)-\(dark ? "dark" : "light")-\(old ? "before" : "after").png"
            try AAGroupHeaderDensityGalleryTests.write(try scene.image(), to: out.appending(path: name))
        }
        print("PROBE mark \(preset) old=\(old) tab=\(TabStripMetrics.standard.closeGlyphSize) row=\(SidebarStyle.rowSymbolSide)")
    }
}
