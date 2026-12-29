import AppKit
import CmuxNextCompat
@testable import CmuxNextSidebar
import Testing

@MainActor
struct SidebarIconButtonAndScrubberFastPathTests {
    @Test func iconButtonUpdateLayerCachesTintAndInvalidatesOnOverrideChange() {
        let button = SidebarIconButton(icon: .actionClose, label: "Close")
        button.frame = NSRect(x: 0, y: 0, width: 24, height: 24)
        var tintApplies = 0
        button.onApplyTint = { tintApplies += 1 }

        button.updateLayer()
        #expect(tintApplies == 1)

        button.updateLayer()
        #expect(tintApplies == 1)

        button.tintOverride = .systemRed
        button.updateLayer()
        #expect(tintApplies == 2)

        button.updateLayer()
        #expect(tintApplies == 2)
    }

    @Test func nowPlayingScrubberCachesApplyColorsAcrossRepeatedCalls() {
        let scrubber = SidebarNowPlayingScrubber(frame: NSRect(x: 0, y: 0, width: 180, height: 28))
        var colorApplies = 0
        scrubber.onApplyColors = { colorApplies += 1 }

        scrubber.applyColors()
        #expect(colorApplies == 1)

        scrubber.applyColors()
        #expect(colorApplies == 1)

        scrubber.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 1)

        let labels = SidebarNowPlaying.Labels(play: "Play", pause: "Pause", previous: "Prev", next: "Next")
        let track = SidebarNowPlaying(title: "Track", isPlaying: false, position: 30, duration: 120, labels: labels)
        scrubber.show(track)
        scrubber.layout()
        #expect(scrubber.elapsedLabel.stringValue == "0:30")
        #expect(scrubber.durationLabel.stringValue == "2:00")
    }
}
