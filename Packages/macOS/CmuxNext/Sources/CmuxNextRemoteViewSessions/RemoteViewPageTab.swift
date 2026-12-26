public import AppKit; public import CmuxNextWakeups
public import CmuxNextBrowser
public import CmuxNextCompat
import CmuxNextIcons
public import CmuxNextRemoteView
import Foundation
import Observation
import os

nonisolated private let remoteViewConnectLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "remote-view.connect")

/// A `remote_view` tab (plans/cmux-next/remote-desktop.md 7): the browser
/// tab record `cmux://remote-view?host=…&target=…&mode=…` shown as the
/// native remote desktop pane, no engine (like `HistoryPageTab`). The
/// stream is never stored; the pane connects while it is visible and
/// pauses while hidden. Navigating it to a web address asks the host
/// (`onNavigate`) to turn the tab into a real page.
///
/// `RemoteViewTabPolicy` decides what it shows: a desktop only in
/// development builds, only for a loopback host, and only after a person
/// opened or confirmed the tab. Until the in-app transport lands only the
/// host `mock` streams; every other case shows `RemoteViewUnavailableView`.
@MainActor
@Observable
public final class RemoteViewPageTab: BrowserTab {
    public let id: BrowserTabID
    public let engineKind: BrowserEngineKind
    public let profileID: BrowserProfileID
    public let presentation: BrowserPresentation = .inView
    public private(set) var state: BrowserTabState
    public let favicon: NSImage? = NSImage.icon(.remoteDisplay, size: 16)
    public let pendingPrompts: [BrowserPrompt] = []
    @ObservationIgnored public weak var delegate: (any BrowserTabDelegate)?
    @ObservationIgnored public weak var keyRouter: (any BrowserKeyRouting)?
    @ObservationIgnored public let record: RemoteViewTabRecord?
    @ObservationIgnored public let contentView: NSView
    @ObservationIgnored public var onNavigate: ((URL) -> Void)?
    @ObservationIgnored private let session: RemoteViewPageSession?

    /// A Cloud machine's desktop is a plain pane, like a chat: no address bar row over it
    /// (https://github.com/manaflow-ai/cmux/issues/66910). Other remote view tabs keep theirs.
    public var hidesToolbar: Bool { record?.cloudDesktop == true }

    /// `decision` is `RemoteViewTabPolicy`'s answer for the record at `url`; `cloudTransport`
    /// reaches a Cloud machine's desktop over the app's Cloud tunnel; `loginKeychain` is the app's one
    /// guard of the Keychain UI switch (a VNC sign-in).
    public init(id: BrowserTabID, engine: BrowserEngineKind, profile: BrowserProfileID, url: URL, decision: RemoteViewTabDecision,
         closeTab: @escaping @MainActor () -> Void, connect: @escaping @MainActor (URL) -> Void,
         cloudTransport: RemoteViewPageSession.CloudDesktopTransport? = nil,
         cloudRd: RemoteViewPageSession.CloudRdTransport? = nil, displayName: String? = nil,
         personInput: (@MainActor () -> Void)? = nil, connectionTarget: RemoteConnectionTarget? = nil,
         upstreamPermissions: any RemoteUpstreamPermissions = SystemUpstreamPermissions(), loginKeychain: LoginKeychain) {
        self.id = id
        self.engineKind = engine
        self.profileID = profile
        let parsed: RemoteViewTabRecord? = switch decision {
        case let .connect(value), let .confirm(value): value
        case .unavailable: RemoteViewTabRecord(url: url)
        }
        record = parsed
        // A Cloud machine's tab and pane read its name, not its id.
        var state = BrowserTabState(url: url, title: displayName ?? RemoteViewTabRecord.tabTitle(parsed))
        state.phase = .finished
        self.state = state
        // The machine as the Connect card names it; the connecting card keeps that name in the same frame.
        func gateTarget(_ record: RemoteViewTabRecord) -> RemoteConnectionTarget {
            connectionTarget ?? RemoteConnectionTarget(name: record.cloudDesktop ? (displayName ?? "") : (displayName ?? record.host), kind: .desktop)
        }
        switch decision {
        case let .connect(record):
            let session = RemoteViewPageSession.make(record: record, closeTab: closeTab, cloudTransport: cloudTransport, cloudRd: cloudRd,
                                                     displayName: displayName, personInput: personInput)
            session?.useUpstreamPermissions(upstreamPermissions)
            session?.useLoginKeychain(loginKeychain)
            (session?.view as? RemoteDesktopPaneView)?.connectionTarget = gateTarget(record)
            self.session = session
            contentView = session?.view ?? RemoteViewUnavailableView(content: .unavailable(.noTransport(host: record.host)))
        case let .confirm(record):
            session = nil
            let target = gateTarget(record)
            let notice = RemoteViewUnavailableView(content: .confirmTarget(target))
            // Connect starts view mode; control is the toolbar toggle.
            notice.onConnect = {
                remoteViewConnectLogger.notice("remote view Connect pressed")
                connect(record.url)
            }
            contentView = notice
        case let .unavailable(reason):
            session = nil
            contentView = RemoteViewUnavailableView(content: .unavailable(reason))
        }
        Self.live.add(self)
        remoteViewConnectLogger.notice("remote view page created: awaiting confirmation=\(self.debugConnect != nil, privacy: .public), session=\(self.streams, privacy: .public)")
    }

    /// Every live remote view tab, for `remote_view.*` and `debug.remote_view` (weak).
    // singleton-allow: a weak registry the control socket's remote view methods read; it holds no tab alive.
    public static let live = NSHashTable<RemoteViewPageTab>.weakObjects()

    /// The Connect button of a tab that asks first; nil for any other tab.
    public var debugConnect: (() -> Void)? { (contentView as? RemoteViewUnavailableView)?.onConnect }

    /// The tab's session, when it streams.
    public var debugSession: RemoteViewPageSession? { session }

    /// Whether the tab shows a remote desktop session (not a Connect prompt or an unavailable notice).
    public var streams: Bool { session != nil }

    /// Sets the session's quality preset (`remote.setQuality`); false when the tab streams no session.
    @discardableResult
    public func selectQuality(_ preset: RemoteQualityPreset) -> Bool {
        guard let session else { return false }
        session.selectQuality(preset)
        return true
    }

    /// What a row of the session toolbar's Quality menu runs (the App routes it to `remote.setQuality`).
    public var onPickQuality: ((RemoteQualityPreset) -> Void)? {
        get { session?.pickQuality }
        set { session?.pickQuality = newValue }
    }

    public func load(_ url: URL) {
        if RemoteViewTabRecord.matches(url) { return }
        onNavigate?(url)
    }

    /// Reload never reconnects: after Stop only the pane's Reconnect (a
    /// person) starts a new session, never `browser reload` automation.
    public func reload() {}
    public func goBack() {}
    public func goForward() {}
    public func stop() { session?.pause() }

    public func setFocused(_ focused: Bool) {
        guard focused, let window = contentView.window else { return }
        window.makeFirstResponder(session?.focusTarget ?? contentView)
    }

    public func setContentVisible(_ visible: Bool) {
        contentView.isHidden = !visible
        if visible { session?.resume() } else { session?.pause() }
    }

    public func snapshot() async throws -> CGImage {
        guard let rep = contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds) else { throw BrowserTabError.snapshotUnavailable }
        contentView.cacheDisplay(in: contentView.bounds, to: rep)
        guard let image = rep.cgImage else { throw BrowserTabError.snapshotUnavailable }
        return image
    }

    public func evaluate(_ script: String, world: BrowserScriptWorld, gesture: BrowserScriptGesture) async throws -> BrowserJSValue { throw BrowserTabError.closed }
    public func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool) async -> BrowserFindResult { .none }
    public func clearFind() {}
    public func setZoom(_ zoom: Double) {}
    public func exitContentFullscreen() {}
    public func showDevTools() {}
    public func close() { session?.end() }
}
