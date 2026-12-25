@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextNowPlaying
import CmuxNextSidebar
import Foundation
import MediaPlayer
import Testing

/// Verifies macOS hardware media keys (F8 Play/Pause, F7 Previous, F9 Next) and Control Center
/// Now Playing / scrubbing through `BrowserNowPlaying`:
/// - Registers `MPRemoteCommandCenter` handlers only while cmux has active media and unregisters
///   them when idle so Spotify/Apple Music keep F8 when cmux plays nothing.
/// - Syncs full `MPNowPlayingInfoCenter` metadata (title, artist, duration, elapsedTime, rate,
///   playbackState).
/// - Dispatches togglePlayPause (F8), play, pause, next (F9), previous (F7), and seek (Control Center)
///   directly to the playing Chromium tab.
@MainActor @Suite struct BrowserNowPlayingTests {
    @MainActor final class FakeSystemBridge: NowPlayingSystemBridge {
        var info: [String: Any]?
        var state: MPNowPlayingPlaybackState = .unknown
        var handlersActive = false
        var handler: (@MainActor @Sendable (BrowserNowPlaying.Command) -> Bool)?
        var canPlayPause = false
        var canPrevious = false
        var canNext = false
        var canSeek = false

        func setNowPlaying(info: [String: Any]?, state: MPNowPlayingPlaybackState) {
            self.info = info
            self.state = state
        }

        func setCommandHandlers(active: Bool, onCommand: @escaping @MainActor @Sendable (BrowserNowPlaying.Command) -> Bool) {
            handlersActive = active
            handler = active ? onCommand : nil
        }

        func setCommandAvailability(canPlayPause: Bool, canPrevious: Bool, canNext: Bool, canSeek: Bool) {
            self.canPlayPause = canPlayPause
            self.canPrevious = canPrevious
            self.canNext = canNext
            self.canSeek = canSeek
        }
    }

    @Test func registersCommandsWhenPlayingDispatchesF8AndUnregistersWhenIdle() async throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://music.youtube.com/watch?v=1")))
        services.cache.install(tab, for: tab.id.rawValue)
        defer { services.cache.browsers[tab.id.rawValue] = nil }

        let bridge = FakeSystemBridge()
        let controller = BrowserNowPlaying(bridge: bridge)
        controller.follow(services)
        defer { controller.follow(nil) }

        // Starts idle: no stolen media keys.
        #expect(!bridge.handlersActive)
        #expect(!bridge.canPlayPause && !bridge.canSeek)

        // Chromium tab starts playing.
        let media = BrowserMediaState(
            title: "day by day", artist: "gothcandy", album: "Single",
            isPlaying: true, isVideo: false, actions: [.nexttrack, .previoustrack],
            position: 42, duration: 210, rate: 1.0, positionDate: Date())
        controller.update([NowPlayingSession(tab: tab.id, media: media)], music: nil)

        #expect(bridge.handlersActive, "active media must register MPRemoteCommandCenter targets")
        #expect(bridge.state == .playing)
        #expect(bridge.canPlayPause && bridge.canPrevious && bridge.canNext && bridge.canSeek)
        #expect(bridge.info?[MPMediaItemPropertyTitle] as? String == "day by day")
        #expect(bridge.info?[MPMediaItemPropertyArtist] as? String == "gothcandy")
        #expect(bridge.info?[MPMediaItemPropertyPlaybackDuration] as? TimeInterval == 210)
        #expect(bridge.info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1.0)
        let elapsed = try #require(bridge.info?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval)
        #expect(abs(elapsed - 42) < 2)

        // Simulate hardware media keys: F8 (toggle), F9 (next), F7 (previous), and Control Center scrub.
        let dispatch = try #require(bridge.handler)
        #expect(dispatch(.toggle))
        #expect(dispatch(.next))
        #expect(dispatch(.previous))
        #expect(dispatch(.seek(95)))

        try await PasswordManagerRouteTests.until({ tab.commands.count >= 4 }, within: .seconds(5)) {
            "media key commands never reached the playing tab (got \(tab.commands.count))"
        }
        #expect(tab.commands.contains(.evaluate(BrowserMediaCommand.playPause.script.source)))
        #expect(tab.commands.contains(.evaluate(BrowserMediaCommand.nextTrack.script.source)))
        #expect(tab.commands.contains(.evaluate(BrowserMediaCommand.previousTrack.script.source)))
        #expect(tab.commands.contains(.evaluate(BrowserMediaCommand.seek(95).script.source)))

        // Pausing updates playbackState and rate while keeping controls available.
        var paused = media
        paused.isPlaying = false
        controller.update([NowPlayingSession(tab: tab.id, media: paused)], music: nil)
        #expect(bridge.handlersActive)
        #expect(bridge.state == .paused)
        #expect(bridge.info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0.0)

        // Stopping/closing unregisters command handlers and clears Now Playing so other apps get F8.
        controller.update([], music: nil)
        #expect(!bridge.handlersActive, "idle cmux must unregister MPRemoteCommandCenter targets")
        #expect(!bridge.canPlayPause && !bridge.canPrevious && !bridge.canNext && !bridge.canSeek)
        #expect(bridge.info == nil)
        #expect(bridge.state == .stopped)
    }
}
