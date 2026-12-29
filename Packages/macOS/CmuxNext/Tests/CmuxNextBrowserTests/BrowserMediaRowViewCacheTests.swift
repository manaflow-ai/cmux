import AppKit
@testable import CmuxNextBrowser
import CmuxNextCompat
import Testing

@MainActor
struct BrowserMediaRowViewCacheTests {
    @Test func skipsRedundantControlIconRebuildsWhenPlaybackStateUnchanged() {
        let playing = BrowserMediaState(
            title: "Track One",
            isPlaying: true,
            isMuted: false,
            isVideo: true,
            canPictureInPicture: true,
            isPictureInPicture: false
        )
        let paused = BrowserMediaState(
            title: "Track One",
            isPlaying: false,
            isMuted: false,
            isVideo: true,
            canPictureInPicture: true,
            isPictureInPicture: false
        )

        let view = BrowserMediaRowView(
            title: "Track One",
            subtitle: "Artist · example.com",
            media: playing,
            artwork: nil,
            onCommand: { _ in },
            onReveal: {}
        )
        #expect(view.controlsUpdateCount == 1)

        view.show(
            title: "Track One",
            subtitle: "Artist · example.com",
            media: playing,
            artwork: nil,
            onCommand: { _ in },
            onReveal: {}
        )
        #expect(view.controlsUpdateCount == 1)

        view.showPictureInPicture(false)
        #expect(view.controlsUpdateCount == 1)

        view.show(
            title: "Track One",
            subtitle: "Artist · example.com",
            media: paused,
            artwork: nil,
            onCommand: { _ in },
            onReveal: {}
        )
        #expect(view.controlsUpdateCount == 2)

        view.showPictureInPicture(true)
        #expect(view.controlsUpdateCount == 3)

        view.showPictureInPicture(true)
        #expect(view.controlsUpdateCount == 3)
    }
}
