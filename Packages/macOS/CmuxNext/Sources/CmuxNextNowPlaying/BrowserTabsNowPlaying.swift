public import AppKit
public import CmuxNextBrowserCore
import CmuxNextCompat
public import CmuxNextSidebar
public import Observation
import CmuxNextWakeups

/// The sidebar Now Playing card's source (cx-ouoxo): the browser tab that
/// plays, in either engine, picked the way macOS Now Playing picks it
/// (`NowPlayingSession.pick`), with its artwork loaded through the tab
/// (its cookies, its proxy). Controls run the media hub's commands on it.
/// The App hands it the tabs (`follow`); reading them while observing tracks them.
@Observable
public final class BrowserTabsNowPlaying: NowPlayingSource {
    @ObservationIgnored private let labels: SidebarNowPlaying.Labels
    @ObservationIgnored private var sessions: () -> [NowPlayingSession] = { [] }
    @ObservationIgnored private var tabURL: @MainActor (BrowserTabID) -> URL?? = { _ in nil }
    @ObservationIgnored private var sendMedia: @MainActor (BrowserTabID, BrowserMediaCommand) async -> Void = { _, _ in }
    @ObservationIgnored private var fetchArtwork: @MainActor (BrowserTabID, URL) async -> NSImage? = { _, _ in nil }
    /// `media.pictureInPicture.enabled`: off, the card offers no Picture in Picture and its button does nothing.
    /// The App sets it; reading it while observing tracks the setting.
    @ObservationIgnored public var allowsPictureInPicture: () -> Bool = { true }
    /// Jumps to the window, workspace, pane, and browser tab playing the shown media.
    @ObservationIgnored public var onRevealTab: ((BrowserTabID) -> Void)?
    /// Bumped when `follow` changes the tabs, so readers look again.
    private var generation = 0
    /// The tab the card showed last; it keeps the card while it plays.
    @ObservationIgnored private var shown: NowPlayingSession?
    /// The shown tab's artwork, small PNG data once loaded (nil while loading or without art).
    private var artwork: (url: URL, data: Data?)?
    private static let artworkSide: CGFloat = 96
    /// How long after a failed artwork fetch the tab is asked again, doubling with each failure
    /// up to ``artworkRetryLimit`` (tests shorten it).
    @ObservationIgnored var artworkRetry: Duration = .seconds(10)
    private static let artworkRetryLimit: Duration = .seconds(300)
    /// The artwork URL whose fetches failed, and how many times in a row.
    @ObservationIgnored private var artworkFailures: (url: URL, count: Int)?
    @ObservationIgnored private let artworkWait = DemandTimer(owner: "now-playing.artwork-retry")

    public init(labels: SidebarNowPlaying.Labels) {
        self.labels = labels
    }

    /// Follows these tabs: the media sessions in either engine, plus media command and artwork fetch hooks.
    public func follow(sessions: @escaping () -> [NowPlayingSession],
                       tabURL: @escaping @MainActor (BrowserTabID) -> URL??,
                       sendMedia: @escaping @MainActor (BrowserTabID, BrowserMediaCommand) async -> Void,
                       fetchArtwork: @escaping @MainActor (BrowserTabID, URL) async -> NSImage?) {
        self.sessions = sessions
        self.tabURL = tabURL
        self.sendMedia = sendMedia
        self.fetchArtwork = fetchArtwork
        generation &+= 1
    }

    public var nowPlaying: SidebarNowPlaying? {
        _ = generation
        shown = NowPlayingSession.pick(after: shown, from: sessions())
        guard let shown else { return nil }
        let media = shown.media
        return SidebarNowPlaying(
            title: media.title, artist: media.artist, artwork: artworkData(media.artworkURL, tab: shown.tab), isPlaying: media.isPlaying,
            position: media.position, duration: media.duration, rate: media.rate, positionDate: media.positionDate,
            canPrevious: media.actions.contains(.previoustrack), canNext: media.actions.contains(.nexttrack),
            site: Self.site(tabURL(shown.tab) ?? nil),
            canPictureInPicture: media.canPictureInPicture && allowsPictureInPicture(),
            isPictureInPicture: media.isPictureInPicture,
            canReveal: onRevealTab != nil,
            labels: labels)
    }

    /// The page's site as macOS Now Playing names it: its host without `www.`.
    static func site(_ url: URL?) -> String {
        guard let host = url?.host(percentEncoded: false), !host.isEmpty else { return "" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// The tab the card shows, picked as ``nowPlaying`` picks it; nil while no tab plays.
    public var shownTab: BrowserTabID? { nowPlaying == nil ? nil : shown?.tab }

    public func perform(_ command: SidebarNowPlayingCommand) {
        guard let shown else { return }
        if command == .reveal {
            onRevealTab?(shown.tab)
            return
        }
        guard tabURL(shown.tab) != nil else { return }
        if command == .pictureInPicture, !(shown.media.canPictureInPicture && allowsPictureInPicture()) { return }
        let media: BrowserMediaCommand
        switch command {
        case .playPause: media = .playPause
        case .previous: media = .previousTrack
        case .next: media = .nextTrack
        case .seek(let seconds): media = .seek(seconds)
        case .pictureInPicture: media = .pictureInPicture
        case .reveal: return
        }
        let tabID = shown.tab
        Task { [weak self] in
            // A press still in flight when the setting turns off does nothing.
            if media == .pictureInPicture, self?.allowsPictureInPicture() == false { return }
            await self?.sendMedia(tabID, media)
        }
    }

    /// The artwork for `url` once loaded; asks the tab for it the first time, and again a while
    /// after a fetch that failed (the tab was still loading, the network dropped).
    private func artworkData(_ url: URL?, tab id: BrowserTabID) -> Data? {
        guard let url else { return nil }
        if let artwork, artwork.url == url { return artwork.data }
        // Loaded after this read returns, so the read never writes what it observes.
        Task { [weak self] in self?.loadArtwork(url, tab: id) }
        return nil
    }

    private func loadArtwork(_ url: URL, tab id: BrowserTabID) {
        guard artwork?.url != url, tabURL(id) != nil else { return }
        artwork = (url, nil)
        Task { [weak self] in
            let image = await self?.fetchArtwork(id, url)
            guard let self, self.artwork?.url == url else { return }
            // Drawn here (an NSImage stays on the main actor), encoded off it (hang-watch 3cbda935f7).
            let data = await image.flatMap(Self.artworkImage)?.pngDataOffMain()
            guard self.artwork?.url == url else { return }
            guard let data else {
                self.artworkFailed(url)
                return
            }
            self.artworkFailures = nil
            self.artwork = (url, data)
        }
    }

    /// Forgets the failed fetch a while later: readers look again and the next read asks the tab anew.
    private func artworkFailed(_ url: URL) {
        let count = artworkFailures?.url == url ? (artworkFailures?.count ?? 0) + 1 : 1
        artworkFailures = (url, count)
        let delay = min(artworkRetry * (1 << min(count - 1, 16)), Self.artworkRetryLimit)
        artworkWait.schedule(after: delay) { @MainActor [weak self] in
            guard let self, self.artwork?.url == url, self.artwork?.data == nil else { return }
            self.artwork = nil
        }
    }

    /// The image drawn into a small square bitmap, as PNG.
    private static func artworkImage(_ image: NSImage) -> CGImage? {
        let side = Int(artworkSide)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.cgImage
    }
}
