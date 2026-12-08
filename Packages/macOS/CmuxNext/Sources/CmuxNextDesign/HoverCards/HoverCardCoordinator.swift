public import AppKit
import CmuxNextWakeups
import CmuxNextCompat
public import CmuxNextDesignTokens

/// The one owner of hover cards in the app (plans/cmux-next/hovercards.md).
///
/// It holds the pure `HoverCardMachine`, the one card window and the one
/// timer, and turns the world into the machine's events: pointer moves from
/// the sources, a fresh hit test of the pointer after any geometry change
/// (content can move under a still pointer, and tracking areas then send
/// nothing), dismissals, suppressions and removed targets. Nothing polls
/// while no card shows (a pointer resting on a card is the one exception,
/// below): the only timers are one-shot `DemandTimer`s, armed only in a pending,
/// leaving, grace or pinned phase; the event monitor for dismissals exists only
/// while a card is pending or shown.
///
/// Hover intent (`HoverIntentTiming`): a pointer moving from a shown card's
/// target toward the card (the safe triangle, `CGRect.isAimedAt`) does not hand the
/// card to a target it crosses, and a pointer resting on the card keeps it;
/// the card ignores the mouse, so each leave deadline looks where the
/// pointer is (one timer per grace, about five a second, while the pointer
/// rests on the card; any move, click, key or the app going inactive ends it).
@MainActor
public final class HoverCardCoordinator {
    public private(set) var machine = HoverCardMachine()
    private(set) var sources: [ObjectIdentifier: WeakSource] = [:]
    /// The source of each target the machine knows (the last hit, the active one).
    private var owners: [HoverTargetID: WeakSource] = [:]
    private let timer: DemandTimer
    var panel: HoverCardPanel?
    /// The source (or ``HoverCardGroup`` in a window) `panel` last showed a card for. A card moves only
    /// within its own source or group (a sidebar row to the next, to the update card, a tab to the next
    /// in one strip): another's card gets a window of its own, so it never flies across the screen from
    /// the sidebar to a pane's tabs (user 2026-11-09).
    private var panelSource: AnyHashable?
    /// Card windows of a source the pointer left, fading out where they are.
    var retiring: [HoverCardPanel] = []
    /// A card its owner shows in the one card window (`presentOwned`), nil while none does.
    var owned: HoverCardOwned?
    private var activated: HoverTargetID?
    private var monitor: Any?
    /// Pointer moves while a card shows: the card ignores the mouse, so over it no source
    /// sees the pointer leave it; this sees it at once (no wait for a deadline).
    private var moveMonitor: Any?
    /// The card's parent and whether it took mouse moves before the card showed: while a
    /// card shows, the parent takes them everywhere, so moves over the card reach `moveMonitor`.
    private var movesParent: (window: NSWindow, accepted: Bool)?
    /// The last pointer move was on the card.
    private var pointerWasOnCard = false
    private var observers: [MainActorObservation] = []
    /// The last window-server answer to "which window is on top here", for its point and the time it was
    /// asked: valid for one display frame (``topWindowLifetime``), so a burst of relayouts under a still
    /// pointer asks once, and a window of another app or a non-key panel brought forward shows by the
    /// next frame (no notification of this app says so).
    var topWindowCache: (point: CGPoint, at: CFTimeInterval, number: Int)?
    /// One frame at 120 Hz: how long a cached top window holds.
    static let topWindowLifetime: CFTimeInterval = 1.0 / 120
    /// The windows whose sidebar is hidden, held weakly (a new window that reuses a closed one's
    /// identifier never inherits its hide). No source in one of these windows, or in a window attached
    /// to one, gives a target a card; every other window's sources still do. A hidden sidebar was an
    /// app-wide suppression (`HoverSuppression.sidebarHide`): a background or off-screen window with
    /// its sidebar hidden stopped every card in every window, and one closed while hidden stopped them
    /// until relaunch.
    private(set) var hiddenSidebars: [ObjectIdentifier: WeakWindow] = [:]
    /// Machine events delivered (debug report).
    public private(set) var eventCount = 0

    /// The real mouse in screen coordinates (tests inject one).
    public var pointerLocation: () -> CGPoint = { NSEvent.mouseLocation }
    /// The last pointer event's location and the real mouse at that time.
    private var eventPointer: (point: CGPoint, mouse: CGPoint)?
    /// The pointer at the last move, the safe triangle's apex for the next.
    private var lastPointer: CGPoint?
    /// The escape slot beside the row of the last `.besideRow` card, that row's target, and the
    /// row's frame and source when the slot was taken (`HoverCardEscapeGeometry`): the pointer in
    /// it gives that row no card, so moving into the slot dismisses the card and moving on inside
    /// it never brings the card back. Kept after the card hides until the pointer leaves the
    /// slot, or the row moves (a scroll).
    private var escape: (slot: CGRect, target: HoverTargetID, anchor: CGRect, source: WeakSource)?

    /// The pointer now: the last pointer event's location while the real
    /// mouse has not moved since (the same point for real events; the
    /// event's own point for synthesized ones, `debug.mouse`), else the
    /// real mouse (it moved where no source saw it).
    public func currentPointer() -> CGPoint {
        let mouse = pointerLocation()
        if let eventPointer, eventPointer.mouse == mouse { return eventPointer.point }
        return mouse
    }
    /// The clock the cached top window expires on, in seconds (tests inject one).
    public var now: () -> CFTimeInterval = { CACurrentMediaTime() }
    /// The number of the topmost window under a screen point, ignoring
    /// the card itself (tests inject one).
    public var windowNumberAt: ((CGPoint) -> Int?)?
    /// This app's visible windows that take the mouse, front first: a
    /// no-activate run (a capture slot) hit-tests against these. Tests inject
    /// plain numbers and frames, so the window server's state cannot flake them.
    public var ownWindows: () -> [(number: Int, frame: CGRect)] = {
        (NSWindow.windowNumbers(options: []) ?? [])
            .compactMap { NSApp?.window(withWindowNumber: $0.intValue) }
            .filter { $0.isVisible && !$0.ignoresMouseEvents }
            .map { ($0.windowNumber, $0.frame) }
    }
    /// Cards show only while the app is active (always in a no-activate
    /// test run, which is never active); tests inject one.
    public var appIsActive: () -> Bool = { NSApp.isActive || WindowPlacement.noActivate }
    /// `sidebar.hoverCards.enabled` and not calm mode (`ui.calm`): off, the
    /// pointer gives no target a card (a row's, a tab's or a user's custom
    /// one); Show Resource Usage still pins one. Tests inject one.
    public var hoverCardsEnabled: () -> Bool = { DesignSettings.shared.showsHoverCards }
    /// The cold delay is the default one, which opens a card once the pointer stops; a delay the
    /// user set in `sidebar.hoverCards.delay`, 400 ms too, is a fixed wait (review F2 of #38872).
    /// Tests inject one.
    public var delaySettles: () -> Bool = { !DesignSettings.shared.hoverCardDelayIsSet }
    /// A mouse button is down (a press, a drag, a selection): the pointer
    /// gives no target a card, as in Chrome. Tests inject one.
    public var mouseButtonDown: () -> Bool = { NSEvent.pressedMouseButtons != 0 }

    /// Fires a pending card's deadline early once the pointer stops on its target
    /// (`HoverCardTiming.settleQuiet`); armed only while a card is pending.
    private let settleTimer: DemandTimer
    /// Time on the timers' clock, so a test's manual clock moves the pointer's speed too.
    private let elapsed: () -> Duration
    /// The last pointer move and its time, for the pointer's speed.
    private var lastMove: (point: CGPoint, at: Duration)?

    public init(clock: any Clock<Duration> = ContinuousClock()) {
        timer = DemandTimer(owner: "HoverCards.delay", clock: clock)
        settleTimer = DemandTimer(owner: "HoverCards.settle", clock: clock)
        elapsed = Self.stopwatch(clock)
    }

    private static func stopwatch<C: Clock<Duration>>(_ clock: C) -> () -> Duration {
        let start = clock.now
        return { start.duration(to: clock.now) }
    }

    /// App and window notifications, installed with the first source (a
    /// coordinator that never gets one, such as a strip's default before
    /// the App injects the shared one, costs nothing).
    private func installObserversIfNeeded() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(MainActorObservation(DesignSettings.hoverCardsDidChange, center: center) { [weak self] in
            self?.hoverCardsSettingChanged()
        })
        observers.append(MainActorObservation(NSApplication.didResignActiveNotification, center: center) { [weak self] in
            if !WindowPlacement.noActivate { self?.dismiss(.appDeactivated) }
        })
        observers.append(MainActorObservation(NSWorkspace.activeSpaceDidChangeNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] in
            self?.dismiss(.windowResignedKey)
        })
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                     NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            let ended = name != NSWindow.didMoveNotification && name != NSWindow.didResizeNotification
            observers.append(MainActorObservation(name, center: center, read: { $0.object as? NSWindow }) { [weak self] window in
                self?.topWindowCache = nil // a window moved: another may be on top under the pointer now
                self?.windowGeometryChanged(window, liveResizeEnded: ended)
            })
        }
    }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            if let monitor { NSEvent.removeMonitor(monitor) }
            timer.cancel()
            settleTimer.cancel()
        }
    }

    /// A window of this app came front (it became key): the top window cached under the pointer may be under it now.
    public func windowOrderChanged() { topWindowCache = nil }

    // MARK: Sources

    public func register(_ source: any HoverCardSource) {
        installObserversIfNeeded()
        sources[ObjectIdentifier(source)] = WeakSource(source)
    }

    /// The source is going away: its active card ends.
    public func unregister(_ source: any HoverCardSource) {
        sources[ObjectIdentifier(source)] = nil
        let ids = owners.filter { $0.value.source === source || $0.value.source == nil }.map(\.key)
        for id in ids { targetRemoved(id) }
    }

    // MARK: Events

    /// The pointer moved over a source's window, to `point` (screen
    /// coordinates, from the event) when known.
    public func pointerMoved(to point: CGPoint? = nil) {
        if let point { eventPointer = (point, pointerLocation()) }
        let now = currentPointer()
        let timing = HoverIntentTiming.current
        machine.leaveWindow = timing.cardGrace
        machine.aimWindow = timing.cardAim
        // A card the pointer never enters (a horizontal tab's preview) is not there for it: the pointer
        // on it is off its target, as anywhere else, and heads into nothing.
        let card = shownCardFrame.flatMap { shownCardIsEnterable ? $0 : nil }
        let aiming = card?.isAimedAt(from: lastPointer, to: now) == true
        lastPointer = now
        // On the card the pointer is on no target (the card ignores the mouse,
        // so the window under it hit-tests): it holds the card.
        let onCard = card?.contains(now) == true
        pointerWasOnCard = onCard
        let escaped = escapeTarget(at: now)
        // A held mouse button (a press, a drag, a selection) gives no target a card, as in Chrome.
        let hit = onCard || mouseButtonDown() ? nil : hitTest(escaping: escaped)
        // On the card, or between a source's targets: a card that hides on leave waits (on the
        // card it stays while the pointer rests there; Lawrence 2026-10-19: the card touches its
        // tab, and moving onto it must not dismiss it). The escape slot beside a row bridges
        // nothing: the card goes on this move (Leo 2026-10-20). The gap between a row and its
        // card bridges only a pointer heading into the card: one going down past the row lets
        // the card go (Leo 2026-10-20).
        let inGap = card.map { panel?.escapeGeometry?.zone(at: now) == .gap || besideTarget(now, card: $0) } ?? false
        let bridging = hit == nil && !mouseButtonDown()
            && (onCard || (escaped == nil && (inGap ? aiming : bridges(at: now))))
        // A card that hides on leave holds for a pointer aiming into it only beside its row (a
        // sidebar row's card): a tab's card below its strip still swaps at once, as in Chrome.
        let holdsAim = machine.shownTarget?.leave.hidesAtOnce != true || panel?.escapeGeometry != nil
        send(.hit(hit?.target, moved: true, aiming: aiming && holdsAim, bridging: bridging))
        settle(at: now)
    }

    /// A pending card at the default delay opens once the pointer stops on its target
    /// (`HoverCardTiming.settleQuiet` and friends): this move slow enough after the last one opens it
    /// now, else it opens if no move follows within the quiet window. Content moving under a still
    /// pointer sends no move, so it still waits the whole delay.
    private func settle(at point: CGPoint) {
        // The same point again is the same move reported twice (crossing between strips, one event is
        // the exit of one and the entry of the next, review F1 of #38872): not a sample, or it reads
        // as a pointer at rest and opens the card it is passing over.
        if let lastMove, lastMove.point == point { return }
        let at = elapsed()
        let last = lastMove
        lastMove = (point, at)
        guard case .pending(let target, let token) = machine.phase, target.delay == HoverCardTiming.showDelay,
              delaySettles() else {
            settleTimer.cancel()
            return
        }
        if let last, at > last.at, at - last.at <= HoverCardTiming.settleSample {
            let distance = Double(hypot(point.x - last.point.x, point.y - last.point.y))
            if distance / (at - last.at).hoverCardSeconds <= HoverCardTiming.settleSpeed {
                settled(token)
                return
            }
        }
        settleTimer.schedule(after: HoverCardTiming.settleQuiet) { @MainActor [weak self] in
            self?.settled(token)
        }
    }

    /// The pointer stopped on the target `token`'s card waits for: it shows now, as at its deadline.
    private func settled(_ token: Int) {
        settleTimer.cancel()
        guard case .pending(_, let armed) = machine.phase, armed == token else { return }
        timer.cancel()
        send(.deadline(token: token))
    }

    /// `point` is between the shown target's own frame and its card, beside the card (a sidebar
    /// row's card stands at the sidebar's edge, past the row's end): only a pointer heading
    /// into the card keeps it there.
    private func besideTarget(_ point: CGPoint, card: CGRect) -> Bool {
        guard let id = machine.shownTarget?.id,
              let target = owners[id]?.source?.hoverCardTargetFrame(for: id),
              point.y >= card.minY, point.y < card.maxY, !target.contains(point) else { return false }
        return card.minX >= target.maxX ? point.x >= target.maxX && point.x < card.minX
            : point.x < target.minX && point.x >= card.maxX
    }

    /// The shown card's frame on screen, nil while none shows.
    private var shownCardFrame: CGRect? {
        guard machine.shownTarget != nil, let panel, panel.isShowingCard else { return nil }
        return panel.cardFrame
    }

    /// Whether the pointer rests on the shown card now; never on a card it does not enter.
    private func pointerIsOnCard() -> Bool { shownCardIsEnterable && shownCardFrame?.contains(currentPointer()) == true }

    /// The shown card's target lets the pointer onto its card (`HoverTarget.enterable`): a sidebar row's
    /// card does, a horizontal tab's preview does not (user 2026-11-16).
    private var shownCardIsEnterable: Bool { machine.shownTarget?.enterable != false }

    /// The pointer rests on the shown card now (a source holds its targets still while it does: a target
    /// moving under the card would leave the card beside nothing).
    public var pointerIsOnShownCard: Bool { pointerIsOnCard() }

    /// Content in `window` moved or changed (layout, strip or list scroll,
    /// column scroll, an animation frame, tabs added, removed or
    /// reordered). The pointer may now be over another target, or none,
    /// without having moved. Cheap when idle and the pointer is elsewhere.
    /// Nothing during a live resize: the pointer is on the window's edge,
    /// and every strip and list hit-tested again on every frame (resize
    /// jank, Leo on cosmic-gray 2026-10-13). Its end hit-tests once.
    public func geometryChanged(in window: NSWindow?) { geometryChanged(in: window, liveResizeEnded: false) }

    private func geometryChanged(in window: NSWindow?, liveResizeEnded: Bool) {
        // A full screen transition too: AppKit animates a snapshot, the pointer is not over what it shows.
        if !liveResizeEnded, Motion.isLiveResizing(window) { return }
        // Content moving under a held button (a click's relayout, a drag) changes nothing: a hit
        // of nil here would end the click's quiet, and the card would come back on release.
        if mouseButtonDown() { updateCardMouse(); return }
        if machine.phase == .idle, machine.lastHit == nil {
            guard let window, window.frame.contains(currentPointer()) else { return }
        }
        let onCard = pointerIsOnCard()
        let hit = onCard ? nil : hitTest(escaping: escapeTarget(at: currentPointer()))
        // Content moving under a pointer resting on the card keeps the card.
        send(.hit(hit?.target, moved: false, bridging: onCard))
        // A pinned card whose target went away (closed while not hovered).
        if let active = machine.activeTarget, owners[active.id]?.source?.hoverCardAnchor(for: active.id) == nil {
            send(.targetRemoved(active.id))
        }
        // The shown card keeps its place while the layout under it shifts (Leo 2026-11-24: "affected by
        // layout shifts when it shouldnt be"): it moves only to another target the pointer takes (the hit
        // above), and goes with its target. An owner that moves its card on purpose calls `refitOwned`.
        updateCardMouse()
    }

    public func dismiss(_ reason: HoverDismissal) {
        // The app or its Space going away closes an owner's card too (it takes clicks, so it
        // stays through key presses and clicks: its owner closes it then).
        if reason == .appDeactivated || reason == .windowResignedKey, let owned { endOwned(owned.id) }
        send(.dismiss(reason))
    }

    /// Hover cards were turned off: a pending or shown card goes now, a
    /// pinned one (Show Resource Usage) too, since the user just asked for no
    /// cards. Turned on: the next pointer move starts one.
    private func hoverCardsSettingChanged() {
        guard !hoverCardsEnabled(), machine.activeTarget != nil else { return }
        dismiss(.action)
    }
    public func suppress(_ reason: HoverSuppression) { send(.suppress(reason)) }

    /// `window`'s sidebar was hidden or shown. Hidden: no source in that window gives a target a card
    /// (its edge float's rows and its tab strips included), and a card of that window goes now; a card
    /// of another window stays. Shown: the pointer's target gets its card again, as after ``unsuppress(_:)``.
    public func sidebarHidden(_ hidden: Bool, in window: NSWindow) {
        let key = ObjectIdentifier(window)
        hiddenSidebars = hiddenSidebars.filter { $0.value.window != nil }
        guard hidden else {
            if hiddenSidebars.removeValue(forKey: key) != nil { rehitAfterRelease() }
            return
        }
        hiddenSidebars[key] = WeakWindow(window)
        if let active = machine.activeTarget, !belongs(active, to: window) { return }
        send(.dismiss(.action))
    }

    /// `window` closes (its controller's teardown): what it held here goes with it (its hidden
    /// sidebar's hold on its cards). The hold is weak too, so a window freed without one never holds.
    public func windowClosed(_ window: NSWindow) {
        if hiddenSidebars.removeValue(forKey: ObjectIdentifier(window)) != nil { rehitAfterRelease() }
    }

    /// `target` is `window`'s: its source's window is that window or attached to it.
    private func belongs(_ target: HoverTarget, to window: NSWindow) -> Bool {
        guard let source = owners[target.id]?.source?.hoverCardWindow else { return target.window == window.windowNumber }
        var next: NSWindow? = source
        while let current = next {
            if current === window { return true }
            next = current.parent
        }
        return false
    }

    /// `window`, or a window it is attached to, has its sidebar hidden.
    func sidebarIsHidden(over window: NSWindow) -> Bool {
        guard !hiddenSidebars.isEmpty else { return false }
        var next: NSWindow? = window
        while let current = next {
            if hiddenSidebars[ObjectIdentifier(current)]?.window === current { return true }
            next = current.parent
        }
        return false
    }

    /// A hold on cards ended: the pointer's target gets its card again, as after ``unsuppress(_:)``.
    private func rehitAfterRelease() {
        guard !mouseButtonDown() else { return }
        let onCard = pointerIsOnCard()
        send(.hit(onCard ? nil : hitTest(escaping: escapeTarget(at: currentPointer()))?.target, moved: false, bridging: onCard))
    }

    public func unsuppress(_ reason: HoverSuppression) {
        send(.unsuppress(reason))
        guard !mouseButtonDown() else { return }
        let onCard = pointerIsOnCard()
        send(.hit(onCard ? nil : hitTest(escaping: escapeTarget(at: currentPointer()))?.target, moved: false, bridging: onCard))
    }

    public func targetRemoved(_ id: HoverTargetID) {
        send(.targetRemoved(id))
        if machine.lastHit?.id != id, machine.activeTarget?.id != id { owners[id] = nil }
    }

    /// Shows `target`'s card now (Show Resource Usage), owned by `source`.
    public func pin(_ target: HoverTarget, from source: any HoverCardSource) {
        // An inactive app shows no card (its window would stay hidden).
        guard appIsActive() else { return }
        // A window with its sidebar hidden pins no card (the app-wide suppression refused it too).
        if let window = source.hoverCardWindow, sidebarIsHidden(over: window) { return }
        owners[target.id] = WeakSource(source)
        send(.pin(target))
    }

    /// `id`'s content changed: the shown card updates in place.
    /// - Parameter animated: The card grows or folds to its new size on its spring (a tab's picture landing).
    public func contentChanged(_ id: HoverTargetID, animated: Bool = false) {
        guard machine.shownTarget?.id == id, let body = owners[id]?.source?.hoverCardBody(for: id) else { return }
        body.applyTheme()
        panel?.refit(animated: animated)
        updateCardMouse()
    }

    /// Refits a shown card after a local disclosure changes its height without reconfiguring it.
    /// - Parameter animated: The card grows or folds to its new size on the hover cards' motion (its fixed
    ///   corner stays put), as a retarget's resize does; off, it takes the new size at once.
    public func refit(_ id: HoverTargetID, animated: Bool = false) {
        guard machine.shownTarget?.id == id else { return }
        panel?.refit(animated: animated)
        updateCardMouse()
    }

    /// The card shows `id` now.
    public func isShowing(_ id: HoverTargetID) -> Bool { machine.shownTarget?.id == id && panel?.isShowingCard == true }

    // MARK: Machine

    /// Feeds the machine. Events raised while effects run (a target that
    /// vanished before its card could show) queue behind the current one,
    /// so the reducer never re-enters.
    func send(_ event: HoverCardEvent) {
        queue.append(event)
        guard !draining else { return }
        draining = true
        while !queue.isEmpty {
            let next = queue.removeFirst()
            eventCount += 1
            let effects = machine.reduce(next)
            // Sources hear about activation before a body is built, so a
            // card that slides to another target shows that target's data.
            updateActivation()
            for effect in effects { run(effect) }
        }
        draining = false
        updateActivation()
        updateMonitor()
        updateCardMouse()
        pruneOwners()
    }

    /// Whose card window `source`'s cards use: its group's in its window, else its own.
    func cardKey(of source: any HoverCardSource) -> AnyHashable {
        guard let group = source.hoverCardGroup else { return AnyHashable(ObjectIdentifier(source)) }
        return cardKey(group, in: source.hoverCardWindow)
    }

    /// `group`'s card window key in `window` (two windows' sidebars do not share a card).
    func cardKey(_ group: HoverCardGroup, in window: NSWindow?) -> AnyHashable {
        AnyHashable([AnyHashable(group), AnyHashable(window.map(ObjectIdentifier.init))])
    }

    /// The card window for a card of `id` (``cardKey(of:)``): the shown one when it is that key's or
    /// hidden, else a new one, and the other key's card fades out in place (no slide between sources).
    func cardWindow(for id: AnyHashable) -> HoverCardPanel {
        defer { panelSource = id }
        if let panel, panelSource == id || !panel.isVisible { return panel }
        if let old = panel {
            retiring.append(old)
            old.dismiss { [weak self] in self?.retiring.removeAll { !$0.isVisible } }
        }
        let fresh = HoverCardPanel()
        panel = fresh
        return fresh
    }

    private var queue: [HoverCardEvent] = []
    private var draining = false

    private func run(_ effect: HoverCardEffect) {
        switch effect {
        case .schedule(let token, let delay):
            timer.schedule(after: delay) { @MainActor [weak self] in
                guard let self else { return }
                send(.pointerOnCard(pointerIsOnCard()))
                send(.deadline(token: token))
            }
        case .cancelTimer:
            timer.cancel()
            settleTimer.cancel()
        case .show(let target, let sliding):
            // A target takes the card from its owner's content: the owner hears it ended.
            finishOwned()
            guard let source = owners[target.id]?.source, let parent = source.hoverCardWindow, parent.isVisible,
                  let anchor = source.hoverCardAnchor(for: target.id),
                  let body = MotionTrace.measure("hoverCard.body", { source.hoverCardBody(for: target.id) })
            else {
                // The target vanished between the hit test and the show.
                send(.targetRemoved(target.id))
                return
            }
            let panel = cardWindow(for: cardKey(of: source))
            // Main-thread time of each show while `debug.motion` records (one Bool read when off).
            MotionTrace.measure("hoverCard.present") {
                panel.present(body: body.view, anchor: anchor, placement: body.placement, parent: parent,
                              themeAnchor: body.themeAnchor, sliding: sliding, interactive: body.interactive,
                              cornerRadius: body.cornerRadius, entrance: body.entrance, retarget: body.retarget,
                              applyTheme: body.applyTheme)
            }
            // `present` lets an interactive card take the mouse; off the card it gives it back now.
            updateCardMouse()
            // A hover card whose row's escape slot already holds the pointer (it rested in the
            // sidebar's margin beside the row) goes at once: the slot never shows its row's card.
            if case .shown(let shown) = machine.phase, shown.id == target.id, escapeTarget(at: currentPointer()) == target.id {
                send(.hit(nil, moved: false))
            }
        case .hide:
            // The machine's own card: an owner's card in the window stays.
            guard owned == nil else { return }
            panel?.dismiss()
        }
    }

    /// Tells sources when their card starts and stops being pending or shown.
    private func updateActivation() {
        let active = machine.activeTarget?.id
        guard active != activated else { return }
        if let old = activated { owners[old]?.source?.hoverCardDeactivated(old) }
        activated = active
        if let active { owners[active]?.source?.hoverCardActivated(active) }
    }

    /// What the card's monitor sees. Presses only, never releases: a control's own tracking
    /// loop takes its mouse-up, so a press the card accepts (a tab row, Show details) is the
    /// whole click and its release never dismisses the card.
    public static let monitoredEvents: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]

    /// Key presses, clicks and wheel scrolls end a card; the monitor exists
    /// only while one is pending or shown.
    private func updateMonitor() {
        let needed = machine.activeTarget != nil
        if needed, monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: Self.monitoredEvents) { [weak self] event in
                guard let self else { return event }
                return self.handleMonitoredEvent(event)
            }
        } else if !needed, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        updateMoveMonitor()
    }

    /// While a card shows, pointer moves on it or just off it reach the machine: leaving the
    /// card hides it on that move (Lawrence 2026-10-19), not at the next deadline.
    private func updateMoveMonitor() {
        let parent = machine.shownTarget == nil ? nil : panel?.parent
        if movesParent?.window !== parent {
            if let old = movesParent { old.window.acceptsMouseMovedEvents = old.accepted }
            movesParent = parent.map { ($0, $0.acceptsMouseMovedEvents) }
            parent?.acceptsMouseMovedEvents = true
        }
        if parent != nil, moveMonitor == nil {
            moveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                self?.cardPointerMoved(event.window.map { $0.convertPoint(toScreen: event.locationInWindow) })
                return event
            }
        } else if parent == nil, let moveMonitor {
            NSEvent.removeMonitor(moveMonitor)
            self.moveMonitor = nil
            pointerWasOnCard = false
        }
    }

    /// A pointer move seen by `moveMonitor`: only one on the card, or the first off it, is news
    /// (a source reports moves over its own targets itself).
    func cardPointerMoved(_ eventPoint: CGPoint?) {
        let point = eventPoint ?? pointerLocation()
        guard pointerWasOnCard || shownCardFrame?.contains(point) == true else { return }
        pointerMoved(to: point)
    }

    private func pruneOwners() {
        let keep = Set([machine.lastHit?.id, machine.activeTarget?.id].compactMap(\.self))
        owners = owners.filter { keep.contains($0.key) }
    }

    // MARK: Geometry

    private func windowGeometryChanged(_ changed: NSWindow?, liveResizeEnded: Bool) {
        // Each step of a live resize posts the window's resize, and the card waits for the resize's end
        // (`geometryChanged`): no step looks for the window among every source's.
        guard let changed, liveResizeEnded || !Motion.isLiveResizing(changed) else { return }
        // A move that cannot change a card reads no source (a divider drag moves windows no source lives in on every
        // frame, a page's window or a catcher panel, with the button held). Under a held button `geometryChanged` only
        // syncs the card's mouse, which reads no window; with nothing hovered it looks only when the pointer is in the
        // window that moved.
        if mouseButtonDown() { updateCardMouse(); return }
        if machine.phase == .idle, machine.lastHit == nil, !changed.frame.contains(currentPointer()) { return }
        let number = changed.windowNumber
        guard number != panel?.windowNumber,
              let window = sources.values.lazy.compactMap({ $0.source?.hoverCardWindow }).first(where: { $0.windowNumber == number })
        else { return }
        geometryChanged(in: window, liveResizeEnded: liveResizeEnded)
    }

    /// The row whose escape slot holds `point`, if any. While a `.besideRow` card shows, the
    /// slot is that card's; after it hides, the last one lasts until the pointer leaves it.
    private func escapeTarget(at point: CGPoint) -> HoverTargetID? {
        if let shown = machine.shownTarget, let panel, panel.isShowingCard {
            escape = panel.escapeGeometry.flatMap { geometry in
                owners[shown.id].map { (slot: geometry.escapeSlot, target: shown.id, anchor: geometry.anchor, source: $0) }
            }
        }
        guard let escape else { return nil }
        guard escape.slot.contains(point), escape.source.source?.hoverCardAnchor(for: escape.target) == escape.anchor else {
            self.escape = nil
            return nil
        }
        return escape.target
    }

    /// The target under the pointer now, from the sources of the window on top at that point;
    /// never `escaping`, the row whose escape slot the pointer is in (the slot can lie in the
    /// sidebar's margin, where the row's own hit test still finds it).
    private func hitTest(escaping: HoverTargetID?) -> HoverCardHit? {
        guard let hit = hitTest(), hit.target.id != escaping else { return nil }
        return hit
    }

    /// The target under the pointer now, from the sources of the window
    /// on top at that point.
    private func hitTest() -> HoverCardHit? {
        guard appIsActive(), hoverCardsEnabled() else { return nil }
        let point = currentPointer()
        let top = topWindowNumber(at: point)
        for entry in sources.values {
            guard let source = entry.source, let window = source.hoverCardWindow, window.windowNumber == top,
                  !sidebarIsHidden(over: window), let hit = source.hoverCardHit(at: point) else { continue }
            owners[hit.target.id] = entry
            return hit
        }
        return nil
    }

    // MARK: Verification

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds) * 1_000 + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    /// The single-card invariant, checked live in debug builds
    /// (`debug.desync`): at most one card window exists and shows, and it
    /// shows what the machine says.
    public func singleCardViolations() -> [String] {
        var bad: [String] = []
        if HoverCardPanel.liveInstances > 1 + retiring.count { bad.append("\(HoverCardPanel.liveInstances) hover card windows exist") }
        let showing = panel?.isShowingCard == true
        if showing, machine.shownTarget == nil, owned == nil { bad.append("a card shows while the machine has none") }
        if owned != nil, machine.shownTarget != nil { bad.append("an owner's card and \(machine.shownTarget?.id.rawValue ?? "-") share the window") }
        if !showing, let shown = machine.shownTarget, panel?.isVisible != true { bad.append("the machine shows \(shown.id) but no card is on screen") }
        return bad
    }

    /// Presses the button named `label` (its accessibility label: "Show details") in the shown card, as a click
    /// would (`debug.hover_cards {press: ...}`: live recordings of the card's resize). False: no such button shows.
    public func pressShownButton(_ label: String) -> Bool {
        func find(_ view: NSView) -> NSView? {
            if !view.isHidden, view.accessibilityRole() == .button, view.accessibilityLabel() == label { return view }
            for sub in view.subviews { if let hit = find(sub) { return hit } }
            return nil
        }
        guard let body = panel?.body, let button = find(body) else { return false }
        return button.accessibilityPerformPress()
    }

    /// `debug.hover_cards`' commands, run before its report: `dismiss` dismisses the shown card as an app action
    /// would; `press` presses that button in it (``pressShownButton(_:)``). Returns an error to answer, or nil.
    public func debugCommand(dismiss: Bool, press: String?) -> String? {
        if dismiss { self.dismiss(.action) }
        if let press, !pressShownButton(press) { return "no shown card has a \(press) button" }
        return nil
    }

    /// State for `debug.hover_cards`.
    public var report: [String: String] {
        [
            "phase": "\(machine.phase)",
            "last_hit": machine.lastHit?.id.rawValue ?? "-",
            "suppressions": machine.suppressions.map(\.rawValue).sorted().joined(separator: ","),
            "hidden_sidebars": "\(hiddenSidebars.values.filter { $0.window != nil }.count)",
            "enabled": "\(hoverCardsEnabled())",
            "delay_ms": "\(Self.milliseconds(DesignSettings.shared.hoverCardDelay))",
            "pending_target": { if case .pending(let target, _) = machine.phase { target.id.rawValue } else { "-" } }(),
            "shown_target": machine.shownTarget?.id.rawValue ?? "-",
            "quiet": "\(machine.quiet)",
            "card_windows": "\(HoverCardPanel.liveInstances)",
            "retiring_windows": "\(retiring.count)",
            "card_showing": "\(panel?.isShowingCard == true)",
            "card_frame": panel.map { NSStringFromRect($0.cardFrame) } ?? "-",
            "last_present": panel?.lastPresent.text ?? "-",
            "anchor_frame": panel.map { NSStringFromRect($0.anchorFrame) } ?? "-",
            "timer_armed": "\(timer.isScheduled)",
            "monitor": "\(monitor != nil)",
            "sources": "\(sources.values.filter { $0.source != nil }.count)",
            "events": "\(eventCount)",
            "owned": owned?.id.rawValue ?? "-",
            "card_text": panel.map { $0.isShowingCard ? $0.bodyLines.joined(separator: "\n") : "" } ?? "",
        ]
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// The currently interactive card, for synthetic native input proofs.
    /// Coordinates are relative to the card, excluding the window's shadow band.
    public var debugInteractiveCard: (window: NSWindow, frame: CGRect)? {
        guard let panel, panel.isInteractive, panel.isShowingCard else { return nil }
        return (panel, panel.cardFrame)
    }
    #endif
}

struct WeakSource {
    weak var source: (any HoverCardSource)?
    init(_ source: any HoverCardSource) { self.source = source }
}

struct WeakWindow {
    weak var window: NSWindow?
    init(_ window: NSWindow) { self.window = window }
}
