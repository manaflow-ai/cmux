public import AppKit
import CmuxNextCompat
import ObjectiveC

/// Whether one window looks inactive (the keyboard left its family), tracked once per window.
///
/// Every ``WindowMaterialView`` in a window (the window backdrop and each pane with its own art)
/// used to observe the six app-wide key and activation notices itself and read the key window on
/// the next turn: O(material views in the session) work per Cmd-Tab or key change. The window's
/// tracker observes them once, decides once per main-actor turn (a Cmd-Tab posts 3 to 6 notices),
/// and calls only its views, only when the state flips. It lives as long as its window (an
/// associated object), so no process-wide instance exists, and it observes only while the window
/// has a material view or a watcher, or keeps its key look under its pages (every window the window
/// kit installs, ``PageWindowKeyLook``): one check per key change each. A window kept alive with none
/// of those (a reused panel, a swapped backdrop) costs nothing per key change.
@MainActor
final class WindowKeyFamily {
    private weak var window: NSWindow?
    private let environment: WindowKeyEnvironment
    private let views = NSHashTable<WindowMaterialView>.weakObjects()
    /// Views told of each flip (``NSWindow/followKeyFamily(_:)``), held weakly.
    private let followers = NSHashTable<AnyObject>.weakObjects()
    private var deactivateObservers: [UUID: @MainActor () -> Void] = [:]
    private var observers: [MainActorObservation] = []
    /// The keyboard left the window's family after the family held it.
    private(set) var isInactive = false
    /// The window keeps AppKit's key look while its own page window holds the keys
    /// (``PageWindowKeyLook``): its controls are told when that starts or stops while the window is not key.
    var keepsPageKeyLook = false {
        didSet { if keepsPageKeyLook, observers.isEmpty { startObserving() } }
    }
    /// A page window of its own held the keys at the last check (``keepsPageKeyLook``).
    private var pageHeldKey = false
    /// The last flip eased the wash (no key window in an active app) and the keys have not settled since.
    private var easing = false
    /// The window's family has held the keyboard since the tracker started.
    private var familyHeldKey = false
    /// A deferred check is scheduled and has not run: later notices in the same turn need no
    /// check of their own (the check reads the keyboard when it runs, after all of them).
    private var checkPending = false
    /// How many deferred checks it ran (tests read it: one per window per turn of notices).
    private(set) var checks = 0
    /// How many times it called a view's ``WindowMaterialView/updateInactiveTint()`` (tests read it:
    /// 0 when nothing flipped, its window's views only when this window flipped).
    private(set) var viewUpdates = 0
    /// The views it tracks now.
    var viewCount: Int { views.allObjects.count }
    /// It observes the key and activation notices (only while it has a view or a watcher).
    var isObserving: Bool { !observers.isEmpty }
    /// Told when the window starts to look inactive (true: the keyboard left its family after the family held it)
    /// and when it stops; the window's one watcher (``NSWindow/watchKeyFamily(_:)``).
    var onInactiveChange: (@MainActor (Bool) -> Void)? {
        didSet {
            if onInactiveChange != nil, observers.isEmpty { startObserving() }
            if onInactiveChange == nil, !hasReaders { observers.removeAll() }
        }
    }

    /// Someone besides the one watcher reads the state: a material view, a follower, a deactivate subscriber, or the page key look.
    private var hasReaders: Bool { !views.allObjects.isEmpty || !followers.allObjects.isEmpty || !deactivateObservers.isEmpty || keepsPageKeyLook }

    func addDeactivateObserver(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        deactivateObservers[id] = handler
        if observers.isEmpty { startObserving() }
        return id
    }

    func removeDeactivateObserver(_ id: UUID) {
        deactivateObservers.removeValue(forKey: id)
        if onInactiveChange == nil, !hasReaders { observers.removeAll() }
    }

    func follow(_ follower: any KeyFamilyFollowing) {
        followers.add(follower)
        if observers.isEmpty { startObserving() }
    }

    func unfollow(_ follower: any KeyFamilyFollowing) {
        followers.remove(follower)
        if onInactiveChange == nil, !hasReaders { observers.removeAll() }
    }

    private static var key: UInt8 = 0

    /// The tracker of `window`, made on first use with `environment` (a later call returns that
    /// tracker and ignores its argument).
    static func of(_ window: NSWindow, environment: WindowKeyEnvironment = .live) -> WindowKeyFamily {
        if let existing = objc_getAssociatedObject(window, &key) as? WindowKeyFamily { return existing }
        let family = WindowKeyFamily(window: window, environment: environment)
        objc_setAssociatedObject(window, &key, family, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return family
    }

    /// The tracker of `window` when it has one (none is made).
    static func existing(of window: NSWindow) -> WindowKeyFamily? {
        objc_getAssociatedObject(window, &key) as? WindowKeyFamily
    }

    /// Whether the window keeps the key look now: it keeps it under its pages and one of them holds the keys of the
    /// active app (``PageWindowKeyLook``).
    func keepsKeyLookNow() -> Bool {
        guard keepsPageKeyLook, let window, environment.isAppActive(), let key = environment.keyWindow() else { return false }
        return PageWindowKeyLook.holds(key, for: window)
    }

    private init(window: NSWindow, environment: WindowKeyEnvironment) {
        self.window = window
        self.environment = environment
    }

    func add(_ view: WindowMaterialView) {
        DesignSettings.shared.dimFollowers.add(self)
        views.add(view)
        if observers.isEmpty { startObserving() }
    }

    func remove(_ view: WindowMaterialView) {
        views.remove(view)
        guard views.allObjects.isEmpty else { return }
        DesignSettings.shared.dimFollowers.remove(self)
        // The last view left: no one reads the state, so no notice should cost a check.
        if onInactiveChange == nil, !hasReaders { observers.removeAll() }
    }

    private func startObserving() {
        // Any window's key change and the app's activation: the keyboard moving into this
        // window's own Chromium page window resigns this window's key, and leaving from that page
        // window to another app posts nothing on this window.
        let names = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification,
                     NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification]
        observers = names.map { name in
            MainActorObservation(name, center: environment.center) { [weak self] in
                if name == NSApplication.didResignActiveNotification { self?.notifyDeactivated() }
                self?.keyDidMove()
            }
        }
        // Key changes while it did not observe: read where the keyboard is now.
        keyDidMove()
    }

    func inactiveDimChanged() {
        forEachView { $0.updateInactiveTint() }
    }

    private func forEachView(_ body: (WindowMaterialView) -> Void) {
        for view in views.allObjects {
            viewUpdates += 1
            body(view)
        }
    }

    /// Reads where the keyboard is once the notices of this key change have posted (a resign
    /// posts before the next window becomes key, so the key window in between, nil, would flash
    /// the wash), and before Core Animation commits the pass that redraws the window for it.
    private func keyDidMove() { // perf-hot: 0.5ms cmd-tab (every key or activation change, once per window per turn)
        guard !checkPending else { return }
        checkPending = true
        environment.nextTurn { [weak self] in
            guard let self else { return }
            self.checkPending = false
            guard self.isObserving, let window = self.window else { return }
            self.checks += 1
            let key = self.environment.keyWindow()
            // Chromium can make a page window key before the fork places it as this window's
            // child (a browser-tab workspace switch): a parentless page window acts for the main
            // window, as `KeyWindowRole` resolves it.
            let parentlessPage = key.map { $0.parent == nil && $0.sheetParent == nil && PageWindowKeyLook.isChromiumPageWindow($0) } ?? false
            let holds = WindowMaterialView.family(of: window, holds: key, owner: { $0.parent ?? $0.sheetParent })
                || (parentlessPage && window.isMainWindow)
            let active = self.environment.isAppActive()
            self.updatePageKeyLook(of: window, key: key)
            let inactive = WindowMaterialView.looksInactive(appActive: active, familyHoldsKey: holds,
                                                            familyHeldKey: self.familyHeldKey)
            if active, holds { self.familyHeldKey = true }
            let settled = !active || key != nil
            guard inactive != self.isInactive else {
                // A wash easing from an unsettled check lands now that the keys settled.
                if self.easing, settled {
                    self.easing = false
                    self.forEachView { $0.updateInactiveTint(fades: false) }
                }
                return
            }
            self.isInactive = inactive
            self.easing = !settled
            // Settled (another app is active, or a window holds the keys): no fade, so the wash
            // switches with the glass and the window chrome in this pass's transaction
            // (``WindowMaterialView/updateInactiveTint(fades:)``). An active app with no key
            // window may be between a resign and a become that a later pass posts: the wash
            // eases then, so a reversal one pass later does not flash.
            self.forEachView { $0.updateInactiveTint(fades: !settled) }
            self.onInactiveChange?(inactive)
            for follower in self.followers.allObjects { (follower as? any KeyFamilyFollowing)?.keyFamilyChanged(inactive: inactive) }
        }
    }

    /// AppKit redraws a window's controls when the window itself gains or loses key, not when its own page window
    /// takes or gives up the keys while it is not key (the page taking them from the window at a tab switch, the app
    /// coming back with a page key, a panel or another app taking them from a page): the window's views are told
    /// then, once per change.
    private func notifyDeactivated() {
        for handler in Array(deactivateObservers.values) { handler() }
    }

    private func updatePageKeyLook(of window: NSWindow, key: NSWindow?) {
        guard keepsPageKeyLook else { return }
        let held = keepsKeyLookNow()
        guard held != pageHeldKey else { return }
        pageHeldKey = held
        if key !== window { environment.refresh(window) }
    }
}

public extension NSWindow {
    /// Subscribes to app deactivation via this window's shared `WindowKeyFamily` observer.
    @MainActor
    func addAppDeactivateObserver(_ handler: @escaping @MainActor () -> Void) -> UUID {
        WindowKeyFamily.of(self).addDeactivateObserver(handler)
    }

    @MainActor
    func removeAppDeactivateObserver(_ id: UUID) {
        WindowKeyFamily.existing(of: self)?.removeDeactivateObserver(id)
    }

    /// Injects a test `NotificationCenter` for this window's key-family and app-deactivate observers.
    @MainActor
    func setAppDeactivateNotificationCenterForTesting(_ center: NotificationCenter) {
        _ = WindowKeyFamily.of(self, environment: WindowKeyEnvironment(center: center))
    }
}
