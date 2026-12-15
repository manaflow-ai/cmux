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

    /// Connects now unless a session runs.
    func startLocal() {
        guard let session = model.session, session.phase != .connected, session.phase != .connecting else { return }
        session.connect()
    }
}
