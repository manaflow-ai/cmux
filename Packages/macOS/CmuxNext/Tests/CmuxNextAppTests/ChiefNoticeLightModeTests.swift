import AppKit
import CmuxHomeCore
import CmuxHomeRender
@testable import CmuxNextDesign
@testable import CmuxNextHome
import CmuxNextHomeModel
import Testing

/// Leo 2026-12-12: "chief ui looks weird on light mode". The paused-memory notice is native
/// transcript chrome, so its ink follows Home's contrast-adjusted palette on the surface it draws over.
@MainActor @Suite(.serialized, .closesItsWindows) struct ChiefNoticeLightModeTests {
    @Test func noticeUsesHomeSecondaryTextOnALightSurface() throws {
        let theme = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x1F2328))
        let store = ThemeStore()
        let app = ThemeScope(root: store)
        store.apply(theme)
        // A lifted light Home fill is where the old raw chrome token fell below the palette's
        // minimum contrast, matching the light-mode Chief screenshot.
        app.setSurfaceBackgrounds(SurfaceBackgrounds(overrides: [
            .home: SurfaceBackground(color: ThemeRGB(hex: 0xF4F4F4), opacity: 1)
        ]))

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 700))
        app.root(container)
        let home = HomeStore(source: MockHomeSource(options: .immediate))
        let view = HomeNativeTranscriptView(store: home, conversation: ConversationID("conv_chief_notice_light"),
                                             me: ParticipantID("user_me"))
        let window = NSWindow(contentRect: container.bounds, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer {
            view.stop()
            window.close()
        }
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = container
        view.frame = container.bounds
        container.addSubview(view)
        view.showNotice("Chief memory summaries are paused. The Chief still answers.")
        container.layoutSubtreeIfNeeded()

        let palette = container.performWithTheme {
            HomeThemePalette.resolveInScope(active: true, style: view.bubbleStyle)
        }
        let expected = palette.secondaryText.nsColor
        let rawChrome = container.performWithTheme { Palette.textSecondary }
        let actual = try #require(view.noticeLabel.textColor)
        #expect(Self.sameColor(actual, expected), "notice ink should use Home's resolved secondary text")
        #expect(!Self.sameColor(actual, rawChrome), "notice ink should not bypass Home's contrast adjustment")
    }

    private static func sameColor(_ lhs: NSColor, _ rhs: NSColor) -> Bool {
        guard let lhs = lhs.usingColorSpace(.sRGB), let rhs = rhs.usingColorSpace(.sRGB) else { return false }
        return abs(lhs.redComponent - rhs.redComponent) < 0.002
            && abs(lhs.greenComponent - rhs.greenComponent) < 0.002
            && abs(lhs.blueComponent - rhs.blueComponent) < 0.002
            && abs(lhs.alphaComponent - rhs.alphaComponent) < 0.002
    }
}
