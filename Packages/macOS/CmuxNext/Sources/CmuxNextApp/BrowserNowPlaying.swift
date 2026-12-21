import AppKit
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextNowPlaying
import CmuxNextSidebar
import MediaPlayer

/// The playing Chromium tab in macOS Now Playing (Control Center, the lock screen) and on the
/// hardware media keys (F8 Play/Pause, F7 Previous, F9 Next, cx-6qwm.3). Registers remote command
/// targets only while cmux has active media so F8 stays with Spotify/Apple Music when idle. WebKit
/// tabs publish from their GPU process; cmux's music player (cx-imt2i) takes priority via
/// `NowPlayingSources.playerHolds` while `labs.previewFeatures` is on.
final class BrowserNowPlaying {
    typealias Command = NowPlayingRemoteCommand
    typealias Session = NowPlayingSession

    private weak var services: AppServices?
    private let bridge: any NowPlayingSystemBridge
    private var observation: Task<Void, Never>?
    private(set) var current: Session?
    private var music: SidebarNowPlaying?
    private var musicArtwork: (data: Data, artwork: MPMediaItemArtwork)?
    private var musicHolds: Bool { NowPlayingSources.playerHolds(music, tabPlaying: current?.media.isPlaying == true) }
    private var artwork: (url: URL, artwork: MPMediaItemArtwork?)?

    init(bridge: any NowPlayingSystemBridge = SystemNowPlayingBridge()) {
        self.bridge = bridge
    }

    func follow(_ services: AppServices?) {
        self.services = services
        observation?.cancel()
        guard let services else {
            current = nil
            music = nil
            publish()
            return
        }
        observation = Task { [weak self, weak services] in
            for await (sessions, music, preview) in ObservationStream({ [weak services] in
                services.map { (Self.sessions($0), $0.cache.pageRequests.music.nowPlaying, $0.settings?.snapshot.previewFeatures == true) }
                    ?? ([], nil, false)
            }) {
                if !preview, music != nil { services?.cache.pageRequests.music.stop() }
                self?.update(sessions, music: preview ? music : nil)
            }
        }
    }

    @discardableResult
    func perform(_ command: Command) -> Bool {
        if musicHolds, let player = services?.cache.pageRequests.music {
            switch command {
            case .play: player.resume()
            case .pause: player.pause()
            case .toggle: player.perform(.playPause)
            case .next: player.perform(.next)
            case .previous: player.perform(.previous)
            case .seek(let seconds): player.perform(.seek(seconds))
            }
            return true
        }
        guard let current, let tab = browserTab(current.tab) else { return false }
        let media: BrowserMediaCommand = switch command {
        case .play: .play
        case .pause: .pause
        case .toggle: .playPause
        case .next: .nextTrack
        case .previous: .previousTrack
        case .seek(let seconds): .seek(seconds)
        }
        Task { await tab.media(media) }
        return true
    }

    func update(_ sessions: [Session], music: SidebarNowPlaying?) {
        let next = Session.pick(after: current, from: sessions)
        guard next != current || music != self.music else { return }
        current = next
        self.music = music
        publish()
    }

    private static func sessions(_ services: AppServices) -> [Session] {
        services.cache.pageRequests.media.sessions(in: services.cache)
            .filter { $0.entry.tab.engineKind == .cef }
            .map { Session(tab: $0.entry.tab.id, media: $0.media) }
    }

    private func browserTab(_ id: BrowserTabID) -> (any BrowserTab)? {
        services?.cache.browsers.values.first { $0.tab.id == id }?.tab
    }

    private func publish() {
        if musicHolds, let music { return publish(music) }
        guard let current else {
            bridge.setCommandHandlers(active: false) { [weak self] in self?.perform($0) ?? false }
            bridge.setCommandAvailability(canPlayPause: false, canPrevious: false, canNext: false, canSeek: false)
            bridge.setNowPlaying(info: nil, state: .stopped)
            artwork = nil
            return
        }
        let media = current.media
        bridge.setCommandHandlers(active: true) { [weak self] in self?.perform($0) ?? false }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: media.title,
            MPNowPlayingInfoPropertyPlaybackRate: media.isPlaying ? media.rate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: (media.isVideo ? MPNowPlayingInfoMediaType.video : .audio).rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: media.duration == nil,
        ]
        if !media.artist.isEmpty { info[MPMediaItemPropertyArtist] = media.artist }
        if !media.album.isEmpty { info[MPMediaItemPropertyAlbumTitle] = media.album }
        if let duration = media.duration { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let position = media.position(at: Date()) { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position }
        if let artwork, artwork.url == media.artworkURL, let image = artwork.artwork { info[MPMediaItemPropertyArtwork] = image }
        bridge.setNowPlaying(info: info, state: media.isPlaying ? .playing : .paused)
        bridge.setCommandAvailability(
            canPlayPause: true,
            canPrevious: media.actions.contains(.previoustrack),
            canNext: media.actions.contains(.nexttrack),
            canSeek: media.position != nil && (media.duration ?? 0) > 0)
        loadArtwork(media.artworkURL, tab: current.tab)
    }

    private func publish(_ music: SidebarNowPlaying) {
        bridge.setCommandHandlers(active: true) { [weak self] in self?.perform($0) ?? false }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: music.title,
            MPNowPlayingInfoPropertyPlaybackRate: music.isPlaying ? music.rate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: music.position == nil,
        ]
        if !music.artist.isEmpty { info[MPMediaItemPropertyArtist] = music.artist }
        if let duration = music.duration { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let position = music.position(at: Date()) { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position }
        if let data = music.artwork, musicArtwork?.data != data, let image = NSImage(data: data) {
            // crash-allow: the image is never mutated after decoding; MediaPlayer only reads it to draw.
            nonisolated(unsafe) let shown = image
            musicArtwork = (data, MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in shown })
        }
        if let data = music.artwork, let cached = musicArtwork, cached.data == data { info[MPMediaItemPropertyArtwork] = cached.artwork }
        bridge.setNowPlaying(info: info, state: music.isPlaying ? .playing : .paused)
        bridge.setCommandAvailability(canPlayPause: true, canPrevious: true, canNext: music.canNext, canSeek: music.canSeek)
        artwork = nil
    }

    private func loadArtwork(_ url: URL?, tab id: BrowserTabID) {
        guard artwork?.url != url else { return }
        guard let url, let tab = browserTab(id) else {
            artwork = nil
            return
        }
        artwork = (url, nil)
        Task { [weak self] in
            let image = await tab.fetchFavicon(url)
            guard let self, self.artwork?.url == url else { return }
            guard let image else {
                self.artwork = nil
                return
            }
            // crash-allow: the image is never mutated after the fetch; MediaPlayer only reads it to draw.
            nonisolated(unsafe) let shown = image
            self.artwork = (url, MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in shown })
            self.publish()
        }
    }
}
