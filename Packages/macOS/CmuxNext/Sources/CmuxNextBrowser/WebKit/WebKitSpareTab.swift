import AppKit
public import CmuxNextCompat
public import CmuxNextDesign
import CmuxNextWakeups
import Foundation

/// One WebKit tab made at an idle moment before a new tab needs it, so a new WebKit tab's
/// `WKWebView`, its container and its script handlers are not built on the input's turn.
/// Building them held the main thread 29-34 ms per new tab (`switch.content` in
/// `cef-tab-bench.py`'s `webkit_new` and `webkit_url`, light, fleet step d5608a55), two to four
/// frames at 120 Hz, before the tab's page could start loading.
///
/// Chrome keeps a spare renderer for the next navigation (`RenderProcessHostImpl`'s spare
/// RenderProcessHost) and Chrome on Android a spare WebContents outside the tab model
/// (`WarmupManager`); WebKit already prewarms the next web content process itself, so the part
/// left on cmux's main thread is the view, and that is what is made ahead here. The spare holds
/// no page: no navigation ran in it, it has no web content process of its own yet, no history
/// entry and no document, so a take is exactly a fresh tab with another id. It is the default
/// profile's (incognito, other profiles, page-opened windows and machine stores make their tab
/// the ordinary way).
///
/// At most one waits. It is made only once a WebKit tab was made in this process (`noteLikely`;
/// someone who only uses Chromium never pays for it), at an idle moment (no input to the
/// app for `Policy.idleInput` and no menu tracking, waited for with one-shot deadlines; nothing
/// polls), and each take asks for the next one the same way. A memory pressure warning drops it
/// (Chrome's Memory Saver drops spare renderers first), and none is made while the app's level is not
/// normal: each want and each idle moment asks ``MemoryPressureEvents/allowsWarming()``, which reads the
/// level again under pressure, so a missed normal event holds it no longer than the next want.
@MainActor
public final class WebKitSpareTab {
    public struct Policy: Sendable {
        public var idleInput: Duration = .milliseconds(750)

        public init() {}
    }

    private let policy: Policy
    private let timer: DemandTimer
    private let activity: () -> UInt64
    private let isTrackingMenu: () -> Bool
    private var activityMark: UInt64 = 0
    private var pressureObservation: MainActorHandlerRegistration<MemoryPressureLevel>?
    /// The app's memory pressure events (the one owner of the level); nil (tests): no pressure.
    private var memoryPressure: MemoryPressureEvents?
    /// Makes the spare (the engine's ordinary tab, with an id no tab has); nil until the engine sets it,
    /// or once the engine is gone.
    var make: (() -> WebKitTab?)?
    /// The waiting spare, at most one.
    public private(set) var tab: WebKitTab?
    /// Whether a WebKit tab is likely soon (`noteLikely`): no spare is made before.
    public private(set) var isLikely = false
    /// Spares a new tab took in this process (`debug` reports).
    public private(set) var taken = 0

    /// - Parameters: nil `activity` and `isTrackingMenu` read the app's input count and the main run
    ///   loop's menu tracking (a test passes its own).
    public convenience init(policy: Policy = Policy(), clock: any Clock<Duration> = ContinuousClock(),
                            activity: (() -> UInt64)? = nil, isTrackingMenu: (() -> Bool)? = nil,
                            memoryPressure: MemoryPressureEvents? = nil) {
        self.init(policy: policy, clock: clock, activities: .shared, activity: activity, isTrackingMenu: isTrackingMenu, memoryPressure: memoryPressure)
    }

    /// `activities`: the counters a nil `activity` reads (the app's; a test passes its own).
    init(policy: Policy, clock: any Clock<Duration>, activities: ExpectedActivity, activity: (() -> UInt64)?,
         isTrackingMenu: (() -> Bool)?, memoryPressure: MemoryPressureEvents?) {
        self.policy = policy
        self.activity = activity ?? { activities.count(.input) } // the person's input only: terminal output and animation frames are no input (an agent printing never let a spare be made)
        self.isTrackingMenu = isTrackingMenu ?? { RunLoop.main.currentMode == .eventTracking }
        timer = DemandTimer(owner: "WebKitSpareTab.build", clock: clock)
        if let memoryPressure { watch(memoryPressure) }
    }

    /// `waiting`, `scheduled` or `none`.
    public var state: String { tab != nil ? "waiting" : timer.isScheduled ? "scheduled" : "none" }

    /// The app's memory pressure events (`AppServices.memoryPressure`, through `TabContentCache`): a
    /// warning or critical level drops the spare, and none is made until a reading is normal again (the
    /// events own the level and read it again when a spare is wanted; the composition root reads it at start).
    func watch(_ memoryPressure: MemoryPressureEvents) {
        self.memoryPressure = memoryPressure
        pressureObservation = memoryPressure.observe { [weak self] level in
            if level != .normal { self?.drop() } else { self?.scheduleBuild() }
        }
    }

    /// A WebKit tab is likely soon: the next idle moment makes the spare.
    public func noteLikely() {
        isLikely = true
        scheduleBuild()
    }

    /// The waiting spare, which is the caller's from now on, or nil (none ready).
    /// Either way the next idle moment makes the next one.
    func take() -> WebKitTab? {
        isLikely = true
        defer { scheduleBuild() }
        guard let tab else { return nil }
        self.tab = nil
        taken += 1
        return tab
    }

    /// Closes the waiting spare, if any, and stops waiting for an idle moment.
    public func drop() {
        timer.cancel()
        tab?.close()
        tab = nil
    }

    private var shouldBuild: Bool { isLikely && tab == nil && make != nil }

    /// A want (``noteLikely()``, a take, the level back at normal) or an idle moment: the app's events say
    /// whether a spare may be made, reading the level again under pressure.
    private var mayBuild: Bool { shouldBuild && memoryPressure?.allowsWarming() != false }

    private func scheduleBuild() {
        guard mayBuild else { return }
        activityMark = activity()
        timer.schedule(after: policy.idleInput) { @MainActor [weak self] in
            self?.idleDeadline()
        }
    }

    private func idleDeadline() {
        guard mayBuild, let make else { return }
        guard !isTrackingMenu(), activity() == activityMark else { return scheduleBuild() }
        tab = make()
    }
}
