public import CmuxNextCompat
import CmuxNextSettings
public import Foundation

/// The Now Playing player on the New Tab page: what plays (the sidebar card's sources,
/// `NowPlayingSources`) for every agent page, and its controls back to them. App-wide like Now
/// Playing itself: CmuxNextNowPlaying's `NewTabNowPlaying` sets ``track`` and ``onCommand``; each page gets the track at load and
/// handshake and again on every change. Not an AgentPaneView extension: that type is at its size limit.
@MainActor
public final class AgentPaneNowPlaying: NewTabNowPlayingSink {
    public static let shared = AgentPaneNowPlaying()

    /// One player; the App uses `shared`, a test its own (its pages are only the views it pushes to).
    init() {}

    /// What plays, nil while nothing does or the player is hidden (`tabs.newTabNowPlaying`).
    public var track: Track? {
        didSet {
            guard track != oldValue else { return }
            // Held per pane to one per turn, and while nobody sees it: the artwork is a data URL.
            // Only the New Tab screen draws the player.
            for view in views.allObjects { view.shownPushes.push("nowPlaying", to: view, newTabOnly: true) { [weak self] in self?.send(to: $0) } }
        }
    }
    /// Runs a page's control (`nowPlaying.command`) on what plays.
    public var onCommand: ((Command) -> Void)?
    /// The pages pushed so far, held weakly, for the pushes on a change.
    private let views = NSHashTable<AgentPaneView>.weakObjects()

    public typealias Track = NewTabNowPlayingTrack
    public typealias Command = NewTabNowPlayingCommand

    /// The track, read now, as a page host event; `view` then also gets every change.
    func event(for view: AgentPaneView) -> AgentPageEvent {
        views.add(view)
        return .nowPlaying(track)
    }

    /// Pushes the track, read now, to `view`'s page; `view` then also gets every change.
    func push(to view: AgentPaneView) {
        views.add(view)
        send(to: view)
    }

    private func send(to view: AgentPaneView) {
        let event = AgentPageEvent.nowPlaying(track)
        view.deliver([event], scripts: ["window.cmuxAcpmuxBridge?.applyNowPlaying?.(\(event.value.compactText));"])
    }

    /// Runs a page's control; false when the App has not wired the player.
    func perform(_ command: Command) -> Bool {
        guard let onCommand else { return false }
        onCommand(command)
        return true
    }
}

extension NewTabNowPlayingTrack {
    var json: JSONValue {
        var object: [String: JSONValue] = [
            "title": .string(title), "artist": .string(artist), "playing": .bool(isPlaying), "rate": .number(rate),
            "positionDate": .number((positionDate.timeIntervalSince1970 * 1000).rounded()),
            "canPrevious": .bool(canPrevious), "canNext": .bool(canNext),
            "labels": .object(labels.mapValues { .string($0) }),
        ]
        if let artwork { object["artwork"] = .string(artwork) }
        if let position { object["position"] = .number(position) }
        if let duration { object["duration"] = .number(duration) }
        if let source { object["source"] = .string(source) }
        return .object(object)
    }
}

extension NewTabNowPlayingCommand {
    /// The page's params, nil for anything else.
    init?(_ params: [String: Any]?) {
        switch params?["command"] as? String {
        case "playPause": self = .playPause
        case "previous": self = .previous
        case "next": self = .next
        case "open": self = .open
        case "hide": self = .show(false)
        case "show": self = .show(true)
        case "settings": self = .settings
        case "seek":
            guard let seconds = (params?["seconds"] as? NSNumber)?.doubleValue, seconds.isFinite, seconds >= 0 else { return nil }
            self = .seek(seconds)
        default: return nil
        }
    }
}

extension AgentPageEvent {
    /// What plays, for the New Tab page's player (`nowPlaying`); null while nothing does.
    static func nowPlaying(_ track: AgentPaneNowPlaying.Track?) -> AgentPageEvent {
        AgentPageEvent(kind: "nowPlaying", value: track?.json ?? .null)
    }
}
