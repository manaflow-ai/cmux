import CmuxNextWakeups
public import Foundation
public import MediaPlayer

/// Hardware media key and Control Center Now Playing commands dispatched to the active source.
public enum NowPlayingRemoteCommand: Equatable, Sendable {
    case play, pause, toggle, next, previous
    case seek(TimeInterval)

    public init?(rawValue: String) {
        switch rawValue {
        case "play": self = .play
        case "pause": self = .pause
        case "toggle": self = .toggle
        case "next": self = .next
        case "previous": self = .previous
        default: return nil
        }
    }
}

/// Abstraction over macOS `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter` so hardware media
/// keys (F8 Play/Pause, F7 Previous, F9 Next) and Control Center scrubbing can be tested without
/// mutating the test host's system Now Playing session.
@MainActor
public protocol NowPlayingSystemBridge: AnyObject {
    func setNowPlaying(info: [String: Any]?, state: MPNowPlayingPlaybackState)
    func setCommandHandlers(active: Bool, onCommand: @escaping @MainActor @Sendable (NowPlayingRemoteCommand) -> Bool)
    func setCommandAvailability(canPlayPause: Bool, canPrevious: Bool, canNext: Bool, canSeek: Bool)
}

/// Production bridge backed by `MPNowPlayingInfoCenter.default()` and `MPRemoteCommandCenter.shared()`.
/// Registers targets dynamically while cmux owns active media and unregisters them when idle so
/// macOS routes F8 back to Spotify/Apple Music when nothing is playing in cmux.
@MainActor
public final class SystemNowPlayingBridge: NowPlayingSystemBridge {
    private var tokens: [(MPRemoteCommand, Any)] = []

    public init() {}

    public func setNowPlaying(info: [String: Any]?, state: MPNowPlayingPlaybackState) {
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = state
    }

    public func setCommandHandlers(active: Bool, onCommand: @escaping @MainActor @Sendable (NowPlayingRemoteCommand) -> Bool) {
        if !active {
            for (command, token) in tokens {
                command.removeTarget(token)
                command.isEnabled = false
            }
            tokens = []
            return
        }
        guard tokens.isEmpty else { return }
        let commands = MPRemoteCommandCenter.shared()
        let simple: [(MPRemoteCommand, NowPlayingRemoteCommand)] = [
            (commands.playCommand, .play),
            (commands.pauseCommand, .pause),
            (commands.togglePlayPauseCommand, .toggle),
            (commands.nextTrackCommand, .next),
            (commands.previousTrackCommand, .previous),
        ]
        for (remote, command) in simple {
            let token = remote.addTarget { @Sendable _ in
                MainDelivery().run { _ = onCommand(command) }
                return .success
            }
            tokens.append((remote, token))
        }
        let seekToken = commands.changePlaybackPositionCommand.addTarget { @Sendable event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let seconds = positionEvent.positionTime
            MainDelivery().run { _ = onCommand(.seek(seconds)) }
            return .success
        }
        tokens.append((commands.changePlaybackPositionCommand, seekToken))
    }

    public func setCommandAvailability(canPlayPause: Bool, canPrevious: Bool, canNext: Bool, canSeek: Bool) {
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.isEnabled = canPlayPause
        commands.pauseCommand.isEnabled = canPlayPause
        commands.togglePlayPauseCommand.isEnabled = canPlayPause
        commands.previousTrackCommand.isEnabled = canPrevious
        commands.nextTrackCommand.isEnabled = canNext
        commands.changePlaybackPositionCommand.isEnabled = canSeek
    }
}
