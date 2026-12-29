import AppKit
import CmuxNextCompat
@testable import CmuxNextSidebar
import Testing

@MainActor
struct SidebarIconButtonAndScrubberFastPathTests {
    @Test func iconButtonUpdateLayerCachesTintKeyAndInvalidatesOnOverrideChange() throws {
        let button = SidebarIconButton(icon: .actionClose, label: "Close")
        button.frame = NSRect(x: 0, y: 0, width: 24, height: 24)

        button.updateLayer()
        let initialTint = try #require(button.appliedTintKey)

        button.updateLayer()
        #expect(button.appliedTintKey == initialTint)

        button.tintOverride = .systemRed
        button.updateLayer()
        let overrideTint = try #require(button.appliedTintKey)
        #expect(overrideTint != initialTint)

        button.updateLayer()
        #expect(button.appliedTintKey == overrideTint)
    }

    @Test func nowPlayingScrubberCachesThemeKeyAcrossRepeatedCalls() throws {
        let scrubber = SidebarNowPlayingScrubber(frame: NSRect(x: 0, y: 0, width: 180, height: 28))

        scrubber.applyColors()
        let initialTheme = try #require(scrubber.appliedThemeKey)

        scrubber.applyColors()
        #expect(scrubber.appliedThemeKey == initialTheme)

        scrubber.viewDidChangeEffectiveAppearance()
        #expect(scrubber.appliedThemeKey == initialTheme)

        let labels = SidebarNowPlaying.Labels(play: "Play", pause: "Pause", previous: "Prev", next: "Next")
        let track = SidebarNowPlaying(title: "Track", isPlaying: false, position: 30, duration: 120, labels: labels)
        scrubber.show(track)
        scrubber.layout()
        #expect(scrubber.elapsedLabel.stringValue == "0:30")
        #expect(scrubber.durationLabel.stringValue == "2:00")
    }
}
