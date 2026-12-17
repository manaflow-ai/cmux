public import AppKit
import CmuxNextCompat
public import CmuxNextDesign

/// One window's helper app as its sidebar (`SidebarRegionReplacement`): it starts the helper the person chose
/// (`sidebar.workspaceListApp` as `helper:PATH`) as an any-content pane's session of its own, whose view the
/// sidebar keeps in its region from the Chief entry down to the last workspace row.
///
/// One helper process per window: a view has one window, and a helper cmux starts serves one pane (PROTOCOL.md,
/// "A helper as the left sidebar"). The helper is told which window it draws for (``arguments(window:)``).
///
/// It is admitted as every helper is: the launcher starts only code the person added, checks its signature at each
/// start and shows a new build in Preview. Nothing here adds or trusts code, and no card is raised from here: a
/// helper that is not added does not start, and cmux's own sidebar shows.
@MainActor
public final class RemoteLayerSidebarHost: SidebarRegionReplacement {
    /// The session's key among the app's panes (`remoteLayer.state`, `cmux helper state`): `sidebar:WINDOW`.
    public let key: String
    let window: String
    private weak var helpers: RemoteLayerSidebarHelpers?
    /// The chosen helper's session; nil while none is chosen.
    public private(set) var session: RemoteLayerPaneSession?
    public var onChange: (() -> Void)?
    /// The path the session was made for.
    private var path: String?
    private var chosenWatch: Task<Void, Never>?
    private var stateWatch: Task<Void, Never>?

    init(window: String, helpers: RemoteLayerSidebarHelpers) {
        self.window = window
        self.helpers = helpers
        key = Self.key(window: window)
        // task-owner: the window's sidebar (``release()`` cancels it); one watch of which helper draws the sidebar.
        // It starts after this turn, so making a window never waits on a helper.
        chosenWatch = Task { [weak self, weak helpers] in
            for await path in ObservationStream({ [weak helpers] in helpers?.chosenPath }) {
                guard let self else { return }
                self.show(path)
            }
        }
    }

    static func key(window: String) -> String { "sidebar:" + window }

    /// What a sidebar helper is started with, after nothing of its own: that it draws a sidebar, and for which window.
    public nonisolated static func arguments(window: String) -> [String] { ["--cmux-sidebar", "--cmux-window", window] }

    public var view: NSView? { session?.view }

    /// The helper runs and has sent a picture. Starting, not responding, ended, blocked and paused all read false:
    /// cmux's own sidebar shows.
    public var isDrawn: Bool {
        guard let session else { return false }
        return session.phase == .running && session.contextID != 0
    }

    /// Starts the helper at `path` in place of the one shown, or ends it (nil: cmux's own sidebar).
    func show(_ path: String?) {
        guard path != self.path else { return }
        self.path = path
        stateWatch?.cancel()
        stateWatch = nil
        if session != nil {
            helpers?.panes?.close(key)
            session = nil
        }
        if let path, let panes = helpers?.panes {
            panes.prepare(key, source: .launch(path: path, arguments: Self.arguments(window: window)))
            let session = panes.session(for: key)
            session.view.sitsInSidebar = true
            // A pane asks about code that is not added as it opens, since the person just opened it. A sidebar starts
            // with the window, when nobody asked: no card by itself, the sidebar's notice offers Add instead.
            session.onBlocked = nil
            self.session = session
            // task-owner: this session's states, until another helper is chosen or the sidebar goes away.
            stateWatch = Task { [weak self, weak session] in
                // A trigger: every change of the phase or the picture lays the sidebar out again; both compare there.
                for await _ in ObservationStream({ [weak session] in ObservationTrigger(Self.reads(session)) }) {
                    guard let self else { return }
                    self.changed()
                }
            }
        }
        changed()
    }

    /// Reads what ``isDrawn`` and the notice depend on, so the observation follows them.
    private static func reads(_ session: RemoteLayerPaneSession?) -> Int {
        guard let session else { return 0 }
        _ = session.phase
        return Int(session.contextID)
    }

    private func changed() {
        onChange?()
        helpers?.hostChanged()
    }

    /// Ends the helper and the watches (the window's sidebar went away or was made again).
    public func release() {
        chosenWatch?.cancel()
        chosenWatch = nil
        stateWatch?.cancel()
        stateWatch = nil
        if session != nil { helpers?.panes?.close(key) }
        session = nil
        path = nil
        helpers?.released(self)
        onChange?()
    }
}
