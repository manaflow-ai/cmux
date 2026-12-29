import AppKit
import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextNotifications
import Testing

@MainActor
@Suite struct NotificationRowViewCacheTests {
    private static func makeRow(id: String = "n1", title: String = "Build finished", body: String = "All checks green", unread: Bool = true) -> NotificationsPanelRow {
        NotificationsPanelRow(
            id: id,
            title: title,
            subtitle: nil,
            body: body,
            level: .info,
            source: "terminal",
            workspaceTitle: "cmux",
            createdAt: Date(timeIntervalSince1970: 0),
            unread: unread,
            surface: nil,
            terminal: nil
        )
    }

    @Test func notificationRowCachesLineMeasurementsColorsAndLayerAcrossRepeatPasses() {
        _ = NSApplication.shared
        let now = Date(timeIntervalSince1970: 60)
        let row = Self.makeRow()
        let view = NotificationRowView(
            row: row,
            now: now,
            callbacks: .init(open: {}, dismiss: {}, menu: { NSMenu() })
        )
        view.appearance = NSAppearance(named: .aqua)

        var lineComputes = 0
        view.onComputeLines = { lineComputes += 1 }
        var colorApplies = 0
        view.onApplyColors = { colorApplies += 1 }
        var layerUpdates = 0
        view.onUpdateLayer = { layerUpdates += 1 }

        // height(width:) followed by layout() at the same width shares one cached line computation.
        let h = view.height(width: 320)
        view.frame = NSRect(x: 0, y: 0, width: 320, height: h)
        view.layout()
        #expect(lineComputes == 1)

        // Different width invalidates cached lines.
        _ = view.height(width: 280)
        #expect(lineComputes == 2)

        // Configuring identical row + timestamp is a no-op and preserves line cache.
        #expect(!view.configure(row, now: now))
        _ = view.height(width: 280)
        #expect(lineComputes == 2)

        // New content invalidates line cache.
        let updated = Self.makeRow(title: "Deploy ready", body: "Production rollout complete", unread: false)
        #expect(view.configure(updated, now: now))
        _ = view.height(width: 280)
        #expect(lineComputes == 3)

        // Colors and layer updates skip redundant writes at unchanged appearance/selection.
        view.viewDidChangeEffectiveAppearance()
        view.updateLayer()
        let baselineColors = colorApplies
        let baselineLayers = layerUpdates
        view.needsDisplay = false
        view.viewDidChangeEffectiveAppearance()
        #expect(view.needsDisplay)
        view.needsDisplay = false
        view.viewDidMoveToWindow()
        #expect(view.needsDisplay)
        view.updateLayer()
        #expect(colorApplies == baselineColors)
        #expect(layerUpdates == baselineLayers)

        // Appearance flip invalidates color and layer caches.
        view.appearance = NSAppearance(named: .darkAqua)
        view.viewDidChangeEffectiveAppearance()
        view.updateLayer()
        #expect(colorApplies == baselineColors + 1)
        #expect(layerUpdates == baselineLayers + 1)

        // Selection toggle invalidates layer cache.
        view.isSelected = true
        view.updateLayer()
        #expect(layerUpdates == baselineLayers + 2)
    }
}
