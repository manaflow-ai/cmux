import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor
@Suite struct ExtensionsMenuHoverButtonCacheTests {
    private static func drawOffscreen(_ view: NSView) throws {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
    }

    @Test func hoverButtonCachesLabelMeasurementsAndHighlightPathAndSkipsIdleDrawPath() throws {
        _ = NSApplication.shared
        let icon = NSImage(size: NSSize(width: 16, height: 16))
        let button = ExtensionsMenuHoverButton(
            image: icon,
            imageSize: 16,
            imageBox: 24,
            title: "1Password",
            detail: true,
            insets: NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        )
        button.detailLabel.stringValue = "Can read and change site data"

        var titleMeasures = 0
        button.measureTitleSize = { label in
            titleMeasures += 1
            return label.intrinsicContentSize
        }
        var detailMeasures = 0
        button.measureDetailSize = { label in
            detailMeasures += 1
            return label.intrinsicContentSize
        }
        var pathBuilds = 0
        button.buildHighlightPath = { rect, radius in
            pathBuilds += 1
            return NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        }

        // preferredWidth + layout share one cached title & detail measurement.
        let width = button.preferredWidth
        button.frame = NSRect(x: 0, y: 0, width: width, height: button.preferredHeight)
        button.layout()
        _ = button.preferredWidth
        button.layout()
        #expect(titleMeasures == 1)
        #expect(detailMeasures == 1)

        // Updating title or detail text/font invalidates only the changed cache.
        button.titleLabel.stringValue = "uBlock Origin"
        _ = button.preferredWidth
        #expect(titleMeasures == 2)
        #expect(detailMeasures == 1)

        button.detailLabel.stringValue = "When you click the extension"
        button.layout()
        #expect(titleMeasures == 2)
        #expect(detailMeasures == 2)

        button.titleLabel.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        _ = button.preferredWidth
        #expect(titleMeasures == 3)

        // Idle draw skips highlight NSBezierPath allocation completely.
        try Self.drawOffscreen(button)
        #expect(pathBuilds == 0)

        // Selected/highlighted redraws cache NSBezierPath for unchanged bounds and rebuild on resize.
        button.isSelected = true
        try Self.drawOffscreen(button)
        try Self.drawOffscreen(button)
        #expect(pathBuilds == 1)

        button.frame = NSRect(x: 0, y: 0, width: width + 24, height: button.preferredHeight)
        try Self.drawOffscreen(button)
        #expect(pathBuilds == 2)

        // Unchanged setImage is a no-op (does not re-dirty layout).
        button.needsLayout = false
        button.setImage(icon, size: 16)
        #expect(!button.needsLayout)
    }
}
