import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// Caches per-view CoreUI/CoreText lookups on ``WorkspaceStatusView``,
/// ``WorkspaceTabHoverCardRow``, ``SidebarCardSwitch``, and ``SidebarUpdateButton``.
@MainActor @Suite(.serialized) struct WorkspaceStatusAndCardCacheTests {
    @Test func workspaceStatusCachesSymbolsAndSkipsRedundantConfigureAndNilMisses() throws {
        let view = WorkspaceStatusView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        var lookups: [String] = []
        final class Flag { var enabled = false }; let allowBell = Flag()
        view.resolveSymbol = { name, _, _ in
            lookups.append(name)
            if name == "bell", !allowBell.enabled { return nil }
            return NSImage(size: NSSize(width: 10, height: 10))
        }

        let initial = SidebarWorkspaceStatus(entries: [.init(key: "build", text: "Building", icon: "hammer")])
        view.configure(initial, reservesBar: false)
        view.updateLayer()
        view.updateLayer()
        #expect(lookups == ["hammer"])

        // Identical configure is a no-op (does not dirty layout/display again).
        view.layoutSubtreeIfNeeded()
        view.needsDisplay = false
        view.configure(initial, reservesBar: false)
        #expect(!view.needsLayout)
        #expect(!view.needsDisplay)

        // Nil miss is not cached; once available, resolves and caches.
        let missing = SidebarWorkspaceStatus(entries: [.init(key: "alert", text: "Ping", icon: "bell")])
        view.configure(missing, reservesBar: false)
        view.updateLayer()
        allowBell.enabled = true
        view.updateLayer()
        view.updateLayer()
        #expect(lookups == ["hammer", "bell", "bell"])
    }

    @Test func workspaceStatusInvalidatesOnFontPitchAndHeightChange() throws {
        let savedTextSize = DesignSettings.shared.sidebarSections.textSize
        DesignSettings.shared.sidebarSections.textSize = .standard
        defer { DesignSettings.shared.sidebarSections.textSize = savedTextSize }

        let view = WorkspaceStatusView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        let status = SidebarWorkspaceStatus(
            entries: [.init(key: "build", text: "Building", icon: "hammer")],
            progressLabel: "50%"
        )

        try DensityTokens.$scoped.withValue(DensityPreset.ultraCompact.tokens) {
            view.configure(status, reservesBar: true)
            view.updateLayer()
            view.layoutSubtreeIfNeeded()
            view.needsDisplay = false

            let labels = view.subviews.compactMap { $0 as? NSTextField }
            #expect(labels.count == 2)
            let initialText = labels[0].attributedStringValue
            let initialFont = try #require(initialText.attribute(.font, at: initialText.length - 1, effectiveRange: nil) as? NSFont)
            let initialSecondY = labels[1].frame.minY

            // Identical configure under unchanged font and pitch remains a no-op.
            view.configure(status, reservesBar: true)
            #expect(!view.needsLayout)
            #expect(!view.needsDisplay)

            // Live Sidebar Text Size change invalidates even when (status, reservesBar) is unchanged.
            DesignSettings.shared.sidebarSections.textSize = .larger
            view.configure(status, reservesBar: true)
            #expect(view.needsLayout)
            #expect(view.needsDisplay)
            view.updateLayer()
            view.layoutSubtreeIfNeeded()
            view.needsDisplay = false

            let largerText = labels[0].attributedStringValue
            let largerFont = try #require(largerText.attribute(.font, at: largerText.length - 1, effectiveRange: nil) as? NSFont)
            #expect(largerFont.pointSize > initialFont.pointSize)
            #expect(labels[1].frame.minY > initialSecondY)

            // Live density / statusPitch change invalidates even when (status, reservesBar) is unchanged.
            let beforeDensityY = labels[1].frame.minY
            DensityTokens.$scoped.withValue(DensityPreset.spacious.tokens) {
                view.configure(status, reservesBar: true)
                #expect(view.needsLayout)
                #expect(view.needsDisplay)
                view.updateLayer()
                view.layoutSubtreeIfNeeded()
                #expect(labels[1].frame.minY > beforeDensityY)
            }

            // Height-only frame change invalidates layout.
            view.layoutSubtreeIfNeeded()
            #expect(!view.needsLayout)
            view.setFrameSize(NSSize(width: view.frame.width, height: view.frame.height + 12))
            #expect(view.needsLayout)
        }
    }

    @Test func hoverCardRowCachesDetailTextWidthWithoutDoubleMeasuring() {
        let row = WorkspaceTabHoverCardRow(style: .standard)
        var measured: [String] = []
        row.measureDetailTextWidth = { text, font in
            measured.append("\(text)@\(Int(font.pointSize))")
            return CGFloat(text.count) * 6
        }

        // Empty detail skips CoreText completely.
        _ = row.preferredWidth
        #expect(measured.isEmpty)

        let tab = SidebarTab(id: TabID("t1"), title: "Shell", kind: .terminal, folder: "~/Projects/cmux", branch: "main")
        row.configure(tab, now: Date())
        let w1 = row.preferredWidth
        let w2 = row.preferredWidth
        #expect(w1 == w2)
        #expect(measured.count == 1)
    }

    @Test func sidebarCardSwitchAndUpdateButtonCacheCoreTextWidths() {
        let cardSwitch = SidebarCardSwitch()
        var switchMeasured: [String] = []
        cardSwitch.measureTitleTextWidth = { text, font in
            switchMeasured.append("\(text)@\(Int(font.pointSize))")
            return CGFloat(text.count) * 7
        }
        cardSwitch.configure(title: "Always", identifier: "test.always")
        let s1 = cardSwitch.fittingSize
        let s2 = cardSwitch.fittingSize
        #expect(s1 == s2)
        #expect(switchMeasured.count == 1)

        cardSwitch.configure(title: "Never", identifier: "test.never")
        _ = cardSwitch.fittingSize
        #expect(switchMeasured.count == 2)

        let button = SidebarUpdateButton(frame: .zero)
        button.fixedStyle = .inverted
        var buttonMeasured: [String] = []
        button.measureLabelTextWidth = { text, font in
            buttonMeasured.append("\(text)@\(Int(font.pointSize))")
            return CGFloat(text.count) * 7
        }
        button.configure(title: "Restart to Update", enabled: true, help: nil)
        let b1 = button.fittingWidth
        let b2 = button.fittingWidth
        #expect(b1 == b2)
        #expect(buttonMeasured.count == 1)

        button.fixedStyle = .bordered
        _ = button.fittingWidth
        _ = button.fittingWidth
        #expect(buttonMeasured.count == 2)
    }
}
