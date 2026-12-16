import AppKit
public import CmuxScreenKit
import Foundation

/// This Mac's app pane (Leo, 2026-12-14: "im just saying we could try embedding apps"): a pane of one of this
/// Mac's windows connects itself through ``MacScreenLocalHost``, with no hub to ask and no ticket to wait for.
extension MacScreenPane {
    public convenience init(thisMacWindow window: UInt32?, name: String, preferences: ScreenPreferences) {
        self.init(local: MacScreenLocalHost(name: name), window: window, name: name, preferences: preferences)
    }

    /// The window shown first (nil: the main display until one is picked), and a restart that starts a new
    /// local session (a quality, display or window change; there is no ticket to ask for).
    static func prepareLocal(_ session: MacScreenSession, window: UInt32?, model: MacScreenPaneModel, view: MacScreenPaneView) {
        session.wantedWindow = window
        model.currentWindow = window
        session.restart = { [weak session] in session?.connect() }
        view.input.waitForClick()
    }

    /// Follows the app through relaunches and resizes (``MacScreenAppPaneFollow``): a rebuilt DEV build comes
    /// back in this pane, and its window takes the pane's size.
    func setUpFollow() {
        let follow = MacScreenAppPaneFollow(reconnect: { [weak self] id in self?.reattach(to: id) },
                                            cover: { [weak self] on in self?.coverReconnecting(on) })
        appPaneFollow = follow
        view.onScreenSize = { [weak follow] size in follow?.paneResized(size) }
    }

    /// A new local session on window `id` (the app's window back after a relaunch, or the same one resized).
    func reattach(to id: UInt32) {
        guard let session else { return }
        session.wantedWindow = id
        model.currentWindow = id
        session.connect()
    }

    /// While the pane waits for its app or restarts on its resized window, Reconnecting covers the failure card.
    func coverReconnecting(_ on: Bool) {
        let cover = on ? MacScreenRetryCover(card: .connecting(reconnecting: true), detail: "") : nil
        if model.retryCover != cover { model.retryCover = cover }
    }

    /// Tells the follow the session's phase: connected on its window, or ended with the host's reason.
    func followPhase(_ session: MacScreenSession) {
        guard let appPaneFollow else { return }
        var reason: String?
        switch session.phase {
        case let .failed(message, _):
            if case let .host(text)? = session.failureCause { reason = text } else { reason = message }
        case .ended:
            if case let .host(text)? = session.failureCause { reason = text }
        default:
            break
        }
        appPaneFollow.sessionChanged(connected: session.phase == .connected, window: session.wantedWindow, hostReason: reason)
    }

    /// Connects now unless a session runs.
    func startLocal() {
        guard let session = model.session, session.phase != .connected, session.phase != .connecting else { return }
        session.connect()
    }
}
