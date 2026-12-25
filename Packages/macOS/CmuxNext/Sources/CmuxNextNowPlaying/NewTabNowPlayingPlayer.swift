public import Foundation

/// One Now Playing track pushed to the New Tab page, decoupled from `CmuxNextAgentPane`.
public nonisolated struct NewTabNowPlayingTrack: Hashable, Sendable {
    public var title: String
    public var artist: String
    public var artwork: String?
    public var isPlaying: Bool
    public var position: TimeInterval?
    public var duration: TimeInterval?
    public var rate: Double
    public var positionDate: Date
    public var canPrevious: Bool
    public var canNext: Bool
    public var labels: [String: String]
    public var source: String?

    public init(title: String, artist: String, artwork: String? = nil, isPlaying: Bool,
                position: TimeInterval?, duration: TimeInterval?, rate: Double, positionDate: Date,
                canPrevious: Bool, canNext: Bool, labels: [String: String], source: String? = nil) {
        self.title = title; self.artist = artist; self.artwork = artwork; self.isPlaying = isPlaying
        self.position = position; self.duration = duration; self.rate = rate; self.positionDate = positionDate
        self.canPrevious = canPrevious; self.canNext = canNext; self.labels = labels; self.source = source
    }
}

/// A control or menu action sent back from the New Tab page's Now Playing player.
public nonisolated enum NewTabNowPlayingCommand: Equatable, Sendable {
    case playPause, previous, next, seek(TimeInterval), open, show(Bool), settings
}

/// Destination for New Tab page Now Playing updates (the App wires `AgentPaneNowPlaying.shared`).
@MainActor
public struct NewTabNowPlayingPlayer {
    public var setTrack: @MainActor (NewTabNowPlayingTrack?) -> Void
    public var setOnCommand: @MainActor (@escaping @MainActor (NewTabNowPlayingCommand) -> Void) -> Void

    public static let none = NewTabNowPlayingPlayer(setTrack: { _ in }, setOnCommand: { _ in })

    public init(setTrack: @escaping @MainActor (NewTabNowPlayingTrack?) -> Void,
                setOnCommand: @escaping @MainActor (@escaping @MainActor (NewTabNowPlayingCommand) -> Void) -> Void) {
        self.setTrack = setTrack
        self.setOnCommand = setOnCommand
    }
}
