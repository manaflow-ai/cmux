public import Foundation

/// One track as the New Tab page's Now Playing player draws it.
public nonisolated struct NewTabNowPlayingTrack: Hashable, Sendable {
    public var title: String
    public var artist: String
    /// The artwork as a `data:image/png;base64,` URL (a cmux page's CSP allows `img-src data:` only).
    public var artwork: String?
    public var isPlaying: Bool
    /// The position in seconds at `positionDate`; nil without one (a live stream).
    public var position: TimeInterval?
    public var duration: TimeInterval?
    public var rate: Double
    public var positionDate: Date
    public var canPrevious: Bool
    public var canNext: Bool
    /// The controls' titles: play, pause, previous, next.
    public var labels: [String: String]
    /// The name of the app that plays (Spotify, Music) for the menu's Open in; nil for cmux's own.
    public var source: String?

    public init(title: String, artist: String, artwork: String?, isPlaying: Bool, position: TimeInterval?, duration: TimeInterval?,
                rate: Double, positionDate: Date, canPrevious: Bool, canNext: Bool, labels: [String: String], source: String? = nil) {
        self.title = title
        self.artist = artist
        self.artwork = artwork
        self.isPlaying = isPlaying
        self.position = position
        self.duration = duration
        self.rate = rate
        self.positionDate = positionDate
        self.canPrevious = canPrevious
        self.canNext = canNext
        self.labels = labels
        self.source = source
    }
}

/// A New Tab page Now Playing control (`nowPlaying.command {command, seconds}`), or its menu's page items.
public nonisolated enum NewTabNowPlayingCommand: Hashable, Sendable {
    case playPause
    case previous
    case next
    case seek(TimeInterval)
    /// Open in: brings the app that plays forward.
    case open
    /// Hide Now Playing (false) and its Undo (true): `tabs.newTabNowPlaying`.
    case show(Bool)
    /// Now Playing Settings…: Settings at `tabs.newTabNowPlaying`.
    case settings
}

/// Receives the current Now Playing track for the New Tab page and routes its controls back.
@MainActor
public protocol NewTabNowPlayingSink: AnyObject {
    var track: NewTabNowPlayingTrack? { get set }
    var onCommand: ((NewTabNowPlayingCommand) -> Void)? { get set }
}
