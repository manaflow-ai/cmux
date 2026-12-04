public import AppKit
import CmuxNextCompat
import Observation
import CmuxNextWakeups
public import CmuxNextDesignTokens

/// Every input that shapes how indicators look, resolved once: the
/// `appearance.statusIndicator.*` settings plus the Debug Settings
/// tunables. One `Observations` sequence app-wide pushes changes to the
/// registered hosts, so a settings edit restyles every indicator live
/// without a task per row.
public nonisolated struct StatusIndicatorConfig: Hashable, Sendable {
    public var settings: StatusIndicatorSettings
    /// Debug Settings style override (prototype variants).
    public var styleOverride: StatusIndicatorStyle?
    public var arcLength: Double
    public var trackOpacity: Double
    public var dotScale: Double
    public var pulseLow: Double
    public var nativeSteps: Int
    /// Whether loops run (`ui.animationSpeed` and Reduce Motion), and their
    /// periods (Motion loop tokens and their tunables). Part of the config
    /// so a change restarts running animations with the new timing.
    public var animatesLoops: Bool
    public var spinnerPeriod: Double?
    public var pulsePeriod: Double?
    /// The terminal font the braille style draws in (`terminal.fontFamily`).
    public var terminalFontFamily: String?
    /// The status icon set (`appearance.statusIndicator.iconSet`, or the Debug Settings
    /// `status.iconSet` override, cx-kxa2).
    public var iconSet: StatusIconSet
    /// System Reduce Motion (or its test override).
    public var reduceMotion: Bool
    /// The static look draws shapes instead of the Static set's glyphs
    /// (Debug Settings `status.static.shapes`).
    public var staticShapes: Bool
    /// How agent work shows (Debug Settings `status.working`).
    public var workingLook: StatusWorkingLook
    /// Lowest opacity of the working dot's breath.
    public var breathLow: Double { 0.3 }

    public init(settings: StatusIndicatorSettings = StatusIndicatorSettings(), styleOverride: StatusIndicatorStyle? = nil,
                arcLength: Double = 0.72, trackOpacity: Double = 0.22, dotScale: Double = 0.5, pulseLow: Double = 0.35,
                nativeSteps: Int = 8, animatesLoops: Bool = true, spinnerPeriod: Double? = nil, pulsePeriod: Double? = nil,
                terminalFontFamily: String? = nil, iconSet: StatusIconSet = .current, reduceMotion: Bool = false,
                staticShapes: Bool = false, workingLook: StatusWorkingLook = .spinner) {
        self.settings = settings
        self.styleOverride = styleOverride
        self.arcLength = arcLength
        self.trackOpacity = trackOpacity
        self.dotScale = dotScale
        self.pulseLow = pulseLow
        self.nativeSteps = nativeSteps
        self.animatesLoops = animatesLoops
        self.spinnerPeriod = spinnerPeriod
        self.pulsePeriod = pulsePeriod
        self.terminalFontFamily = terminalFontFamily
        self.iconSet = iconSet
        self.reduceMotion = reduceMotion
        self.staticShapes = staticShapes
        self.workingLook = workingLook
    }

    /// The static look (cx-sya4n): the setting says static, or Reduce Motion
    /// is on. Nothing animates and each state draws its own still shape in
    /// the same slot and size, whatever the icon set.
    public var isStatic: Bool { settings.animation == .static || reduceMotion }

    /// The style for a report that asked for `hint`: the Debug Settings
    /// override, else the hint, else the setting.
    public func style(hint: StatusIndicatorStyle?) -> StatusIndicatorStyle {
        styleOverride ?? hint ?? settings.style
    }

    /// The live values (reading them registers Observation dependencies).
    @MainActor public static var current: StatusIndicatorConfig {
        StatusIndicatorConfig(
            settings: DesignSettings.shared.statusIndicator,
            styleOverride: StatusIndicatorTunables.style.override,
            arcLength: StatusIndicatorTunables.arcLength.value,
            trackOpacity: StatusIndicatorTunables.trackOpacity.value,
            dotScale: StatusIndicatorTunables.dotScale.value,
            pulseLow: StatusIndicatorTunables.pulseLow.value,
            nativeSteps: Int(StatusIndicatorTunables.nativeSteps.value.rounded()),
            animatesLoops: Motion.indicators.animatesLoops,
            spinnerPeriod: Motion.indicators.period(.spinner),
            pulsePeriod: Motion.indicators.period(.pulse),
            terminalFontFamily: DesignSettings.shared.terminalFontFamily,
            iconSet: StatusIconSet.resolved(setting: DesignSettings.shared.statusIndicator.iconSet),
            reduceMotion: Motion.reduceMotion,
            staticShapes: StatusIndicatorPlan.staticShapes.value,
            workingLook: StatusWorkingLook.tunable.value)
    }
}

/// A host that redraws its indicators when the config changes.
@MainActor
public protocol StatusIndicatorConfigClient: AnyObject {
    func statusIndicatorConfigDidChange(_ config: StatusIndicatorConfig)
    /// Checks the indicator against what it should show now (its window's visibility, a loop it
    /// lacks) when the app comes back: to the front, unhidden, a window made main, or after sleep.
    func statusIndicatorResync()
}

public extension StatusIndicatorConfigClient {
    func statusIndicatorResync() {
        statusIndicatorConfigDidChange(StatusIndicatorAppearance.shared.config)
    }
}

/// The shared config and its change broadcast.
@MainActor
public final class StatusIndicatorAppearance {
    public static let shared = StatusIndicatorAppearance()

    public private(set) var config: StatusIndicatorConfig
    /// Indicators a resync reached and checked again (`debug.layout_counters` `indicator_resyncs`):
    /// an app activation should touch the indicators on screen only, never every row and tab.
    public static var resyncs: UInt64 = 0
    private let clients = NSHashTable<AnyObject>.weakObjects()
    private var observation: Task<Void, Never>?
    private var reduceMotionObserver: MainActorObservation?
    private var reduceMotionOverrideObserver: (any NSObjectProtocol)?
    private var resyncObservers: [MainActorObservation] = []
    /// Makes the view that plays a row's particles glyph (``SidebarRowGlyphPlayer``); the app layer
    /// sets it. Unset, rows keep their loading indicator.
    public var glyphPlayer: (@MainActor () -> any SidebarRowGlyphPlayer)?
    /// The look's thinking glyph (`agentPane.display.thinking.glyph`) as compact JSON, which
    /// `indicator: "glyph"` plays; the app layer sets it from the settings. Nil while none is set.
    public var lookGlyph: @MainActor () -> String? = { nil }

    /// - Parameters:
    ///   - appCenter: Where the app and window notices arrive (tests post to their own).
    ///   - workspaceCenter: Where the wake notices arrive.
    ///   - endOfTurn: runs a block at the end of this main run loop turn (``resync()``'s once-per-turn mark; tests end
    ///     the turn themselves).
    init(appCenter: NotificationCenter = .default, workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         endOfTurn: @escaping @MainActor (_ block: @escaping @MainActor () -> Void) -> Void = { MainRunLoopBlock.perform($0) }) {
        self.endOfTurn = endOfTurn
        config = StatusIndicatorConfig.current
        startObserving()
        // Reduce Motion is not observable through Observation.
        let center = NSWorkspace.shared.notificationCenter
        reduceMotionObserver = MainActorObservation(NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, center: center) { [weak self] in
            self?.apply(StatusIndicatorConfig.current)
        }
        // The override (tests) is a plain static: re-read synchronously when it
        // changes, or an appearance created before the override keeps the
        // system setting's loops (a runner with Reduce Motion on shows no spinner).
        reduceMotionOverrideObserver = NotificationCenter.default.addObserver(
            forName: Motion.reduceMotionDidChange, object: nil, queue: nil) { [weak self] _ in
            MainDelivery().run { self?.apply(StatusIndicatorConfig.current) }
        }
        observeResyncMoments(app: appCenter, workspace: workspaceCenter)
    }

    /// Indicators pause while their window is hidden and resume on its occlusion notice; a notice
    /// that never comes (a row out of the list when it was posted, a wake that posts none) used to
    /// leave every row's spinner still until its state changed (Leo 2026-10-20). Whenever the app
    /// comes back, every indicator checks itself again.
    private func observeResyncMoments(app: NotificationCenter, workspace: NotificationCenter) {
        let moments: [(NotificationCenter, Notification.Name)] = [
            (app, NSApplication.didBecomeActiveNotification), (app, NSApplication.didUnhideNotification),
            (app, NSWindow.didBecomeMainNotification), (workspace, NSWorkspace.didWakeNotification),
            (workspace, NSWorkspace.screensDidWakeNotification), (workspace, NSWorkspace.sessionDidBecomeActiveNotification),
        ]
        resyncObservers = moments.map { center, name in
            MainActorObservation(name, center: center,
                                 read: { name == NSWindow.didBecomeMainNotification ? ($0.object as? NSWindow) : nil }) { [weak self] window in
                self?.resync(window: window)
            }
        }
    }

    /// Tracks what already resynced in this main run loop turn so overlapping activation notices
    /// (`didBecomeActive`, `didBecomeMain`) never resync the same window twice.
    private var resyncedAllThisTurn = false
    private var resyncedWindowsThisTurn: Set<ObjectIdentifier> = []
    private var resyncedNonViewThisTurn = false
    private var resyncResetScheduled = false
    /// Monotonic counter incremented on each executed resync pass, so hidden indicators that
    /// temporarily unregistered can tell on unhide whether they missed a resync.
    private(set) var resyncEpoch: UInt64 = 0
    private let endOfTurn: @MainActor (_ block: @escaping @MainActor () -> Void) -> Void

    /// Tells every client to check its indicator again (`statusIndicatorResync`), once per main run loop turn: one
    /// Cmd-Tab posts both `didBecomeActive` and `didBecomeMain`, and each walked every indicator of the session (HOT
    /// PATH AUDIT frames, cmd-tab). The first moment of a turn runs at once, so nothing waits.
    public func resync() { // perf-hot: 0.5ms cmd-tab (every app activation; once per turn)
        resync(window: nil)
    }

    /// Runs one resync pass for all clients (`targetWindow == nil`) or scoped to `targetWindow`
    /// (`NSWindow.didBecomeMainNotification` with an `NSWindow` object), querying
    /// `window.occlusionState` at most once per distinct window across the pass.
    func resync(window targetWindow: NSWindow?) {
        guard !resyncedAllThisTurn else { return }
        let targetID = targetWindow.map(ObjectIdentifier.init)
        if let targetID, resyncedWindowsThisTurn.contains(targetID) { return }
        if !resyncResetScheduled {
            resyncResetScheduled = true
            endOfTurn { [weak self] in
                self?.resyncedAllThisTurn = false
                self?.resyncedWindowsThisTurn.removeAll(keepingCapacity: true)
                self?.resyncedNonViewThisTurn = false
                self?.resyncResetScheduled = false
            }
        }
        let alreadyResyncedWindows = resyncedWindowsThisTurn
        let alreadyResyncedNonView = resyncedNonViewThisTurn
        if let targetID {
            resyncedWindowsThisTurn.insert(targetID)
        } else {
            resyncedAllThisTurn = true
        }
        resyncEpoch &+= 1
        var windowVisibility: [ObjectIdentifier: Bool] = [:]
        func isVisible(_ window: NSWindow) -> Bool {
            let id = ObjectIdentifier(window)
            if let cached = windowVisibility[id] { return cached }
            let visible = window.occlusionState.contains(.visible)
            windowVisibility[id] = visible
            return visible
        }
        var ranNonView = false
        for case let client as any StatusIndicatorConfigClient in clients.allObjects {
            if let view = client as? StatusIndicatorView {
                let viewWindow = view.window
                if let targetWindow {
                    guard viewWindow === targetWindow else { continue }
                } else if let viewWindow, alreadyResyncedWindows.contains(ObjectIdentifier(viewWindow)) {
                    continue
                }
                guard let viewWindow, !view.isHidden, !view.isHiddenOrHasHiddenAncestor else {
                    view.markOwesResync()
                    continue
                }
                view.resync(windowVisible: isVisible(viewWindow))
                continue
            }
            if let view = client as? NSView {
                if let targetWindow {
                    guard view.window === targetWindow else { continue }
                } else if let viewWindow = view.window, alreadyResyncedWindows.contains(ObjectIdentifier(viewWindow)) {
                    continue
                }
                client.statusIndicatorResync()
                continue
            }
            guard !alreadyResyncedNonView else { continue }
            ranNonView = true
            client.statusIndicatorResync()
        }
        if ranNonView { resyncedNonViewThisTurn = true }
    }

    /// Adds `client`; it is told about every later change (weakly held).
    public func register(_ client: any StatusIndicatorConfigClient) {
        clients.add(client)
    }

    /// Removes `client` until it registers again (e.g. while unmounted or parked under a hidden ancestor).
    public func unregister(_ client: any StatusIndicatorConfigClient) {
        clients.remove(client)
    }

    /// Settings previews and commits publish to mounted indicators in the same main-actor turn.
    /// The observation task still follows Debug tunables and motion changes made elsewhere.
    public func refresh() {
        apply(StatusIndicatorConfig.current)
    }

    private func startObserving() {
        guard observation == nil else { return }
        observation = Task { [weak self] in
            for await next in ObservationStream({ StatusIndicatorConfig.current }) {
                guard let self else { return }
                self.apply(next)
            }
        }
    }

    /// Sets the config and tells every client (tests call it directly).
    func apply(_ next: StatusIndicatorConfig) {
        guard next != config else { return }
        config = next
        for case let client as any StatusIndicatorConfigClient in clients.allObjects {
            client.statusIndicatorConfigDidChange(next)
        }
    }
}
