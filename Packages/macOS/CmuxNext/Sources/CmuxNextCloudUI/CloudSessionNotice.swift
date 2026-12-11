public import AppKit
public import CmuxNextCloud
import CmuxNextCompat
public import CmuxNextDesign
import CmuxNextWakeups
import Network

/// What ``CloudSessionNotice`` reads and drives: cmux's sign-in (``CloudAuth``; a fake in tests).
@MainActor
public protocol CloudSessionSource: AnyObject, Sendable {
    /// A cmux session is live.
    var isSignedIn: Bool { get }
    /// The last session ended by itself, not by the person's own Sign out (``CloudAuth/sessionEndedBySelf``).
    var sessionEndedBySelf: Bool { get }
    /// The session is kept from the cache with no answer from the server (``CloudAuth/isSessionUnverified``).
    var isSessionUnverified: Bool { get }
    /// The one sign-in every entry point opens (``CloudAuth/beginSignIn(selectAccount:)``).
    @discardableResult
    func beginSignIn(selectAccount: Bool) -> Task<Bool, Never>
    /// The person closed the "session expired" notice.
    func dismissSessionEnd()
    /// Checks the kept session with the server again.
    func verifySession() async
}

extension CloudAuth: CloudSessionSource {}

/// The cmux account's own word when its session changes by itself (Leo, 12-10: "i was also
/// slightly concerned about logging in and out as a cmux account new user type thing logged in or
/// out"). A session that ended by itself (its refresh token refused, its tokens gone, the server
/// refused it: ``CloudAuth/sessionEndedBySelf``) used to sign the person out with no word; now one
/// notice says "Your cmux session expired" with Sign In, which opens the same sign-in as every other
/// entry point. A session kept from the cache at an offline launch (``CloudAuth/isSessionUnverified``)
/// stays signed in, and the notice says it could not be verified, with Retry. The person's own Sign
/// out shows nothing.
///
/// Both are standard toasts that stay until closed (`CmuxToastCenter`), in the workspace window the
/// key or main window acts for, else the frontmost visible one. The state lives in the auth layer;
/// this only reads it. Closing the expired notice forgets why the session ended; closing the offline
/// one keeps it closed until the session's state changes. The next sign-in or a check that succeeds
/// ends either. While unverified, the network coming back checks the session again by itself.
@MainActor
public final class CloudSessionNotice {
    static let toastID = "cloud.session"

    /// What the notice shows now.
    enum Shown: Equatable, Sendable {
        /// Nothing to say: a live, verified session, or signed out by the person (or never signed in).
        case quiet
        /// The last session ended by itself: Sign In.
        case expired
        /// Signed in from the cache with no answer from the server: Retry.
        case unverified
    }

    private let source: any CloudSessionSource
    private let toasts: CmuxToastCenter
    private let window: @MainActor () -> NSWindow?
    private var handle: CmuxToastHandle?
    private var current = Shown.quiet
    /// The person closed the offline notice since the session's state last changed.
    private var closedByPerson = false
    private var pathMonitor: NWPathMonitor?
    /// Looks for a workspace window again while the notice has none to show in (``waitForWindow()``).
    private let windowWait = DemandTimer(owner: "cloud.session.window")
    /// Looks left before the notice gives up on a window; nil while it is not looking.
    private var windowLooks: Int?

    /// Follows `source` (the app's ``CloudAuth``). `toasts` and `window` are for tests.
    public init(source: any CloudSessionSource, toasts: CmuxToastCenter = .shared,
                window: @escaping @MainActor () -> NSWindow? = CloudSessionNotice.workspaceWindow) {
        self.source = source
        self.toasts = toasts
        self.window = window
    }

    /// The workspace window (``WindowKind/main``) the key or main window acts for, else the
    /// frontmost visible one.
    public static func workspaceWindow() -> NSWindow? {
        let candidates = [NSApp.keyWindow, NSApp.mainWindow].compactMap { $0?.windowKindRoot } + NSApp.orderedWindows
        return candidates.first { $0.windowKind == .main && $0.isVisible }
    }

    /// What `source`'s state asks for.
    static func shown(_ source: any CloudSessionSource) -> Shown {
        if source.sessionEndedBySelf { return .expired }
        if source.isSignedIn, source.isSessionUnverified { return .unverified }
        return .quiet
    }

    /// Follows the session until the returned task is cancelled; the caller keeps it (the app,
    /// with Cloud's other observers, for the app's lifetime).
    public func start() -> Task<Void, Never> {
        startWatchingNetwork()
        // task-owner: the caller's; one main-actor step per change of what the notice shows
        return Task { [source] in
            for await shown in ObservationStream({ Self.shown(source) }) {
                self.apply(shown)
            }
            self.stop()
        }
    }

    /// Ends the notice and the network watch.
    func stop() {
        pathMonitor?.cancel()
        pathMonitor = nil
        windowWait.cancel()
        end()
    }

    func apply(_ shown: Shown) {
        if shown != current { (closedByPerson, windowLooks) = (false, nil) }
        current = shown
        switch shown {
        case .quiet:
            end()
        case .expired:
            show(CmuxToast(id: Self.toastID, message: CloudSessionStrings.expired,
                           action: CmuxToast.Action(title: CloudSessionStrings.signIn), duration: CmuxToast.untilClosed))
        case .unverified:
            guard !closedByPerson else { return }
            show(CmuxToast(id: Self.toastID, message: CloudSessionStrings.unverified,
                           action: CmuxToast.Action(title: CloudSessionStrings.retry), duration: CmuxToast.untilClosed))
        }
    }

    private func show(_ toast: CmuxToast) {
        if let handle, !handle.isDismissed, handle.toast == toast { return }
        guard let window = window() else { return waitForWindow() }
        windowLooks = nil
        // The same id replaces the notice that shows in that window, in place.
        if let handle, !handle.isDismissed { end() }
        let shown = toasts.show(toast, in: window)
        handle = shown
        shown.onAction = { [weak self] in self?.runAction() }
        shown.onDismiss = { [weak self, weak shown] reason in
            guard let self, let shown, handle === shown else { return }
            handle = nil
            guard reason == .closed else { return }
            switch current {
            case .expired: source.dismissSessionEnd()
            case .unverified: closedByPerson = true
            case .quiet: break
            }
        }
    }

    /// No workspace window to show in yet (a session that ended before the launch's first window):
    /// look again each second, for a minute at most.
    private func waitForWindow() {
        let left = (windowLooks ?? 60) - 1
        windowLooks = left
        guard left > 0 else { return }
        windowWait.schedule(after: .seconds(1)) { @MainActor [weak self] in
            guard let self, handle == nil else { return }
            apply(current)
        }
    }

    private func runAction() {
        switch current {
        case .expired:
            source.beginSignIn(selectAccount: false)
        case .unverified:
            verify()
        case .quiet:
            break
        }
    }

    /// Checks the session again; a check that still finds no answer shows the notice again.
    private func verify() {
        let source = source
        // task-owner: one session check; ends with its bounded validation
        Task {
            await source.verifySession()
            self.apply(Self.shown(source))
        }
    }

    private func end() {
        let shown = handle
        handle = nil
        shown?.dismiss()
    }

    /// The network coming back while the session is unverified checks it again (no timer, no poll).
    private func startWatchingNetwork() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        // The first update reports the path as it is at start: no change, so no check.
        let reported = Mutex(false)
        monitor.pathUpdateHandler = { [weak self] path in
            let first = reported.withLock { seen in
                defer { seen = true }
                return !seen
            }
            guard !first, path.status == .satisfied else { return }
            MainDelivery().run { [weak self] in
                guard let self, source.isSessionUnverified else { return }
                verify()
            }
        }
        // Nothing waits for a path update: the network's state, then at most one session check.
        monitor.start(queue: .global(qos: .utility))
        pathMonitor = monitor
    }
}

/// The session notice's text (table Cloud).
enum CloudSessionStrings {
    static var expired: String {
        String(localized: "cloud.session.expired", defaultValue: "Your cmux session expired. Sign in again.",
               table: "Cloud", bundle: .localizedModule)
    }

    static var signIn: String {
        String(localized: "cloud.session.signIn", defaultValue: "Sign In", table: "Cloud", bundle: .localizedModule)
    }

    static var unverified: String {
        String(localized: "cloud.session.unverified", defaultValue: "Offline — couldn't verify your cmux session.",
               table: "Cloud", bundle: .localizedModule)
    }

    static var retry: String {
        String(localized: "cloud.session.retry", defaultValue: "Retry", table: "Cloud", bundle: .localizedModule)
    }
}
