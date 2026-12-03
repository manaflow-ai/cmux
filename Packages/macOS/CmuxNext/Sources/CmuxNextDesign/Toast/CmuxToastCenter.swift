public import AppKit
public import CmuxNextDesignTokens
import CmuxNextWakeups
import os

/// The one toast presenter (R96). Toasts show on their window's overlay
/// (`CmuxToastHosting`: native views on the R84 `WindowOverlayHost` in the app, `CmuxToastOverlayHost`), at most
/// three per window with the newest at the bottom (`CmuxToastStack`). Each
/// ends after its duration on the injected clock; the pointer on a toast
/// holds it. Cmd-Z runs the newest undo toast only when the focused
/// responder has nothing of its own to undo: the key dispatcher (owned by
/// the keybindings lead) asks `takesUndoKey(in:)` and calls `runUndo(in:)`.
@MainActor
public final class CmuxToastCenter {
    /// The app's center: the kinds hidden with Don't Show Again persist in the app's defaults, and the look
    /// and timing follow Debug Settings. Centers made in tests keep their choices in memory.
    public static let shared = CmuxToastCenter(neverShow: CmuxToastNeverShowStore(defaults: .standard), tunables: .shared,
                                               styles: CmuxToastStyleStore(defaults: .standard))

    private struct Entry {
        let handle: CmuxToastHandle
        weak var window: NSWindow?
        let timer: DemandTimer
        /// Details is on: the whole message and its detail show.
        var showsDetails = false
        /// The pointer is on it, as the host last reported: its time does not end it.
        var hovered = false
    }

    /// Draws the toasts. The app sets its native host once at startup (its composition root), before
    /// any toast shows; until then toasts are kept and timed but drawn nowhere.
    public var host: any CmuxToastHosting
    private let clock: any Clock<Duration>
    private var entries: [Int: Entry] = [:]
    private var stacks: [ObjectIdentifier: CmuxToastStack] = [:]
    /// The window of each stack that shows toasts, so the host hears when its last toast goes.
    private var windows: [ObjectIdentifier: WeakWindow] = [:]
    private struct WeakWindow { weak var window: NSWindow? }
    private var nextSerial = 1
    /// Notices the person closed, quiet until their timer ends.
    private var quieted: [QuietKey: DemandTimer] = [:]
    /// How long a notice the person closed stays quiet: the same message
    /// (same id and detail, no action) asked for again in that time does not show.
    /// A toast with an action (Undo, Reopen, Retry) is never quieted.
    public var closedCooldown: Duration = .seconds(120)
    /// The ids of runs whose working toast the person closed (``CmuxToast/working``): each update of the
    /// run's progress under a changed message would get past the quiet above. Its result ends it.
    private var closedWorking: Set<String> = []
    /// The kinds the person hid with Don't Show Again (``CmuxToast/offersNeverShow``): a toast of one
    /// never shows. The shared center's store persists in `UserDefaults.standard`.
    public let neverShow: CmuxToastNeverShowStore
    /// Where the toasts' look and timing are read (``CmuxToastTuning``): Debug Settings' store in the
    /// app (inert in Release, so the code defaults), a test's own store in tests.
    public let tunables: TunableStore
    /// The toast look and timing now (Debug Settings > Toasts, else the defaults).
    public var tuning: CmuxToastTuning { CmuxToastTuning(store: tunables) }
    /// The style the person picked in the Toast Playground; the shared center's persists in
    /// `UserDefaults.standard`. A pick restyles every toast showing (``pick(_:)``).
    public let styles: CmuxToastStyleStore
    /// The style every toast draws in now, unless it names its own (``CmuxToast/style``): toasts v2
    /// (``v2``) while it is on, else the pick.
    public var style: CmuxToastStyle { v2 ? .v2 : styles.style }
    /// Settings > Advanced > Experiments > Toasts v2 (`experiments.toastsV2`, off by default): every toast draws in
    /// ``CmuxToastStyle/v2``, and closing a tab or workspace or archiving a chat offers Undo. The app sets it
    /// from the setting; turning it on or off redraws the toasts showing.
    public var v2 = false {
        didSet { if v2 != oldValue { redrawEveryWindow() } }
    }

    /// Settings > Advanced > Experiments > Quiet Toasts (`experiments.quietToasts`, off by default): a person's
    /// toast shows only when it has something to do or say back (a real action, an error, a run's progress or its
    /// result, a prompt, the echo of a change being made); a plain confirmation goes to the log and ``notices``
    /// only (Leo, 2026-11-28: "i just dont think toasts all the time popping up is really that
    /// useful/interesting/actionable"). The rule is `toast.route` in cmux-design-core.
    public var quietToasts = false

    /// Who raised a toast that does not say (``CmuxToast/cause`` nil). The app answers from the action run in
    /// progress (a run that is not the person's own: ``CmuxToast/Cause/background``); by default, the person.
    public var causeOfUntagged: @MainActor () -> CmuxToast.Cause = { .person }
    /// The newest toasts asked for, shown or not, oldest first (at most ``noticeLimit``): what a background
    /// notice said, for the log readers and `cmux debug toast`, instead of a card over the person's work.
    public private(set) var notices: [CmuxToastNotice] = []
    public static let noticeLimit = 200

    /// A notice by what it says: its id, message and detail.
    private struct QuietKey: Hashable {
        let id: String
        let message: String
        let detail: String?
        init(_ toast: CmuxToast) {
            id = toast.id
            message = toast.message
            detail = toast.detail
        }
    }

    /// - Parameters:
    ///   - neverShow: The hidden kinds; in memory by default (the app injects its persisted one).
    ///   - tunables: Where the look and timing are read; a store of its own, inert, by default (the
    ///     code defaults). The app passes Debug Settings' store.
    public init(clock: any Clock<Duration> = ContinuousClock(), host: any CmuxToastHosting = CmuxToastNoHost(),
                neverShow: CmuxToastNeverShowStore = CmuxToastNeverShowStore(defaults: nil), tunables: TunableStore = TunableStore(),
                styles: CmuxToastStyleStore = CmuxToastStyleStore(defaults: nil)) {
        self.clock = clock
        self.host = host
        self.neverShow = neverShow
        self.tunables = tunables
        self.styles = styles
        styles.follow(self)
    }

    /// Makes `style` the style of every toast and prompt: it persists, and every toast showing, in every
    /// window, is drawn in it at once (a toast that names its own style keeps it).
    public func pick(_ style: CmuxToastStyle) {
        // The store tells its followers, this center first among them (``toastStyleDidChange(_:)``).
        styles.pick(style)
    }

    /// Gives the host every window's toasts again, so it draws them in the style picked now.
    private func redrawEveryWindow() {
        for key in Array(stacks.keys) { render(key) }
    }

    // MARK: Showing

    @discardableResult
    public func show(_ toast: CmuxToast, in window: NSWindow) -> CmuxToastHandle {
        let serial = nextSerial
        nextSerial += 1
        let handle = CmuxToastHandle(serial: serial, toast: toast, center: self)
        // The run's result shows, even after its working toast was closed.
        if !toast.working { closedWorking.remove(toast.id) }
        // A one-window toast ends its copy in every other window, and in this one too when it stays
        // quiet below: a never-ending working toast is never left behind (``CmuxToast/oneWindow``).
        if toast.oneWindow {
            let quiet = isQuieted(toast)
            for (other, entry) in entries where entry.handle.toast.id == toast.id && (quiet || entry.window !== window) { end(other, .replaced) }
        }
        let key = ObjectIdentifier(window)
        var stack = stacks[key] ?? CmuxToastStack()
        // A working toast's result takes its slot, wherever it rests: one card turns into its result.
        let resolves = stack.serials.contains { entries[$0]?.handle.toast.id == toast.id && entries[$0]?.handle.toast.tone == .working }
        // Raised by an agent, a script or a background event with nothing for the person to do, or (Quiet Toasts) a
        // plain confirmation: it goes to the log and ``notices`` (parseable), never over what the person is doing.
        let cause = toast.cause ?? causeOfUntagged()
        let route = Self.route(toast, cause: cause, quiet: quietToasts, resolvesWorking: resolves)
        if !route.shows {
            record(toast, cause: cause, shown: false, why: route.why)
            // A working toast this one would have resolved does not wait on: the run's result went to the log.
            for (other, entry) in entries where entry.handle.toast.id == toast.id { end(other, .replaced) }
            handle.finish(.closed)
            return handle
        }
        // The person closed this notice a moment ago, or hid its kind for good: it does not show.
        let quieted = isQuieted(toast) || (toast.offersNeverShow && neverShow.isHidden(toast.kind))
        record(toast, cause: cause, shown: !quieted, why: quieted ? "closed" : nil)
        if quieted {
            handle.finish(.closed)
            return handle
        }
        let newest = stack.serials.last
        // The same toast again while it shows (a repeated refusal): it stays in place and is not announced again.
        let repeats = newest.flatMap { entries[$0]?.handle.toast } == toast
        let replaced = stack.push(serial: serial, id: toast.id, undo: toast.action?.isUndo == true, keepsSlot: resolves,
                                  noticeKind: toast.hasRealAction ? nil : toast.kind)
        stacks[key] = stack
        entries[serial] = Entry(handle: handle, window: window, timer: DemandTimer(owner: "toast", clock: clock))
        // The host draws the change as one transition: a same-id predecessor goes at once (its
        // successor takes its slot, and two different toasts never crossfade); one pushed over the
        // limit fades out while the rest restack.
        for old in replaced { end(old, .replaced, render: false) }
        // Its time starts before the host draws it: a toast that appears under a still pointer
        // holds at once (the host reports the pointer from its draw).
        startTimer(serial)
        render(key)
        if !repeats {
            NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                .announcement: toast.message, .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
        }
        return handle
    }

    /// Logs the toast as one JSON line (`com.cmuxterm.app.next`, category `toast`) and keeps it in ``notices``.
    private func record(_ toast: CmuxToast, cause: CmuxToast.Cause, shown: Bool, why: String?) {
        let notice = CmuxToastNotice(at: Date(), id: toast.id, kind: toast.kind, message: toast.message, detail: toast.detail,
                                     cause: cause, shown: shown, why: why)
        notices.append(notice)
        if notices.count > Self.noticeLimit { notices.removeFirst(notices.count - Self.noticeLimit) }
        let line = notice.jsonLine
        Self.log.notice("\(line, privacy: .public)")
    }

    private static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "toast")

    /// The toasts `window` shows, oldest first.
    public func toasts(in window: NSWindow) -> [CmuxToast] {
        (stacks[ObjectIdentifier(window)]?.serials ?? []).compactMap { entries[$0]?.handle.toast }
    }

    // MARK: Undo key

    /// Whether Cmd-Z in `window` goes to a toast: an undo toast shows and the
    /// focused responder has nothing to undo (a text field, terminal, editor
    /// or page with its own undo keeps the key).
    public func takesUndoKey(in window: NSWindow) -> Bool {
        guard let serial = stacks[ObjectIdentifier(window)]?.newestUndo else { return false }
        let responder = window.firstResponder
        // The toast's own step on top of the responder's undo stack does not take the key from it.
        return !Self.responderCanUndo(responder) || entries[serial]?.handle.ownsUndoTop?(responder?.undoManager) == true
    }

    /// Runs the newest undo toast's action in `window`; false when none shows.
    @discardableResult
    public func runUndo(in window: NSWindow) -> Bool {
        guard let serial = stacks[ObjectIdentifier(window)]?.newestUndo, let handle = entries[serial]?.handle else { return false }
        handle.runAction()
        return true
    }

    /// Runs the action of the newest toast with `id` in `window`, as its
    /// button does (Details shows or hides the details in place); false when
    /// none shows or it has no action.
    @discardableResult
    public func runAction(id: String, in window: NSWindow) -> Bool {
        let serials = stacks[ObjectIdentifier(window)]?.serials ?? []
        guard let serial = serials.reversed().first(where: { entries[$0]?.handle.toast.id == id }),
              let entry = entries[serial], let action = entry.handle.toast.action else { return false }
        if action.revealsDetails { toggleDetails(serial) } else { entry.handle.runAction() }
        return true
    }

    /// Closes the newest toast with `id` in `window`, as its close button
    /// does; false when none shows.
    @discardableResult
    public func close(id: String, in window: NSWindow) -> Bool {
        let serials = stacks[ObjectIdentifier(window)]?.serials ?? []
        guard let serial = serials.reversed().first(where: { entries[$0]?.handle.toast.id == id }) else { return false }
        closedByPerson(serial)
        return true
    }

    /// Ends the toast with `id` in every window (a run that ended with nothing to say, after its working
    /// toast showed in a window no longer in front). Unlike the close button it quiets nothing.
    public func close(id: String) {
        closedWorking.remove(id)
        for (serial, entry) in entries where entry.handle.toast.id == id { end(serial, .closed) }
    }

    /// The responder chain from `responder` has an undo manager that can undo.
    public static func responderCanUndo(_ responder: NSResponder?) -> Bool {
        responder?.undoManager?.canUndo == true
    }

    // MARK: Hover

    /// The pointer on a toast holds it; leaving starts its full time again.
    ///
    /// The hold never trusts the host's report alone: a pointer exit can go unreported (an exit during a drag from
    /// another view, which tracking areas do not deliver: the terminal's "Option or Shift + drag selects text" hint
    /// shows mid-drag, under the dragging pointer, and stayed until closed, manaflow-ai/cmux#73296). So the toast's
    /// time keeps running while held, and when it ends the host computes the pointer again
    /// (``CmuxToastHosting/refreshPointer(in:)``): a toast still under the pointer gets its full time again, one
    /// the pointer left ends.
    public func setHovered(_ hovered: Bool, _ handle: CmuxToastHandle) {
        guard let entry = entries[handle.serial], entry.hovered != hovered else { return }
        entries[handle.serial]?.hovered = hovered
        if !hovered { startTimer(handle.serial) }
    }

    /// Whether the pointer holds the toast `serial` (tests, diagnostics).
    public func isHeld(serial: Int) -> Bool { entries[serial]?.hovered ?? false }

    // MARK: Quiet after close

    /// Whether `toast` is a notice the person closed less than
    /// ``closedCooldown`` ago (same id, message and detail, no action), or a working toast of a run
    /// whose working toast the person closed (any message, until its result).
    public func isQuieted(_ toast: CmuxToast) -> Bool {
        toast.action == nil && (quieted[QuietKey(toast)] != nil || toast.working && closedWorking.contains(toast.id))
    }

    /// The close button: the toast ends, and a notice without an action
    /// stays quiet for ``closedCooldown``; a working one, for the rest of its run (the next run's shows).
    func closedByPerson(_ serial: Int) {
        if let toast = entries[serial]?.handle.toast, toast.action == nil, toast.working {
            closedWorking.insert(toast.id)
        } else if let toast = entries[serial]?.handle.toast, toast.action == nil, closedCooldown > .zero {
            let quiet = QuietKey(toast)
            quieted[quiet]?.cancel()
            let timer = DemandTimer(owner: "toast.quiet", clock: clock)
            quieted[quiet] = timer
            timer.schedule(after: closedCooldown) { @MainActor [weak self] in self?.quieted[quiet] = nil }
        }
        end(serial, .closed)
    }

    // MARK: The host's reports

    /// The person clicked the toast's action button: Details shows or hides the details in place;
    /// any other action runs and ends the toast.
    public func personRanAction(serial: Int) {
        guard let entry = entries[serial], let action = entry.handle.toast.action else { return }
        if action.revealsDetails { toggleDetails(serial) } else { entry.handle.runAction() }
    }

    /// The person clicked the prompt's second action: it runs and ends the toast.
    public func personRanSecondaryAction(serial: Int) {
        entries[serial]?.handle.runSecondaryAction()
    }

    /// Runs the second action of the newest toast with `id` in `window`, as its button does; false when
    /// none shows or it has none.
    @discardableResult
    public func runSecondaryAction(id: String, in window: NSWindow) -> Bool {
        let serials = stacks[ObjectIdentifier(window)]?.serials ?? []
        guard let serial = serials.reversed().first(where: { entries[$0]?.handle.toast.id == id }),
              let entry = entries[serial], entry.handle.toast.secondaryAction != nil else { return false }
        entry.handle.runSecondaryAction()
        return true
    }

    /// The person clicked the toast's Don't Show Again: its kind is hidden for good, and every toast of
    /// it ends in every window. A toast that does not offer it (an Undo, one that waits) is left alone.
    public func personChoseNeverShow(serial: Int) {
        guard let toast = entries[serial]?.handle.toast, toast.offersNeverShow else { return }
        neverShow.hide(toast.kind)
        for (other, entry) in entries where entry.handle.toast.kind == toast.kind && entry.handle.toast.offersNeverShow {
            end(other, .closed)
        }
    }

    /// The person clicked the toast's close button.
    public func personClosed(serial: Int) {
        guard entries[serial] != nil else { return }
        closedByPerson(serial)
    }

    /// The pointer came onto or left the toast `serial`: on it, the toast holds.
    public func pointer(onToast serial: Int, _ hovered: Bool) {
        guard let handle = entries[serial]?.handle else { return }
        setHovered(hovered, handle)
    }

    /// `window` closed: its toasts end.
    public func windowClosed(_ window: NSWindow) {
        let key = ObjectIdentifier(window)
        for serial in stacks[key]?.serials ?? [] { end(serial, .closed, render: false) }
        stacks[key] = nil
        windows[key] = nil
    }

    // MARK: Details

    /// Details on or off: the toast shows its whole message and detail, or hides them again; the
    /// host restacks the window's toasts on its new height.
    private func toggleDetails(_ serial: Int) {
        guard var entry = entries[serial], let window = entry.window else { return }
        entry.showsDetails.toggle()
        entries[serial] = entry
        render(ObjectIdentifier(window))
    }

    /// Whether the toast `serial` shows its details now.
    public func showsDetails(serial: Int) -> Bool { entries[serial]?.showsDetails ?? false }

    // MARK: Ending

    func end(_ serial: Int, _ reason: CmuxToastDismissReason, render again: Bool = true) {
        guard let entry = entries.removeValue(forKey: serial) else { return }
        entry.timer.cancel()
        if let window = entry.window {
            let key = ObjectIdentifier(window)
            stacks[key]?.remove(serial)
            if again { render(key) }
        }
        entry.handle.finish(reason)
    }

    /// Gives the host the window's toasts as they are now, oldest first.
    private func render(_ key: ObjectIdentifier) {
        let serials = stacks[key]?.serials ?? []
        let newestUndo = stacks[key]?.newestUndo
        guard let window = serials.lazy.compactMap({ self.entries[$0]?.window }).first ?? windows[key]?.window else { return }
        windows[key] = serials.isEmpty ? nil : WeakWindow(window: window)
        // Cmd-Z runs the newest undo toast only: only its Undo shows the key.
        let shown = serials.compactMap { serial in
            entries[serial].map {
                CmuxToastShown(serial: serial, toast: $0.handle.toast, showsDetails: $0.showsDetails,
                               showsUndoKey: serial == newestUndo)
            }
        }
        host.show(shown, in: window, center: self)
    }

    private func startTimer(_ serial: Int) {
        guard let entry = entries[serial], entry.handle.toast.duration != CmuxToast.untilClosed else { return }
        entry.timer.schedule(after: tuning.shownDuration(of: entry.handle.toast)) { @MainActor [weak self] in
            self?.timeUp(serial)
        }
    }

    /// The toast's time ended: it ends, unless the pointer is on it now (computed again, not the last report).
    private func timeUp(_ serial: Int) {
        guard let entry = entries[serial] else { return }
        if entry.hovered, let window = entry.window {
            host.refreshPointer(in: window)
            if entries[serial]?.hovered == true {
                startTimer(serial)
                return
            }
        }
        end(serial, .timeout)
    }
}

/// One shown toast. `onAction` runs once when its action runs; `onDismiss`
/// once when it ends, with the reason.
@MainActor
public final class CmuxToastHandle {
    public let toast: CmuxToast
    public var onAction: (() -> Void)?
    /// Runs once when the prompt's second action runs (``CmuxToast/secondaryAction``).
    public var onSecondaryAction: (() -> Void)?
    public var onDismiss: ((CmuxToastDismissReason) -> Void)?
    /// Whether this toast's step is the top of the given undo stack (an undo
    /// toast that also put its step on the window's undo stack): Cmd-Z then
    /// stays the toast's while it shows.
    public var ownsUndoTop: ((UndoManager?) -> Bool)?
    public private(set) var isDismissed = false
    let serial: Int
    private weak var center: CmuxToastCenter?

    init(serial: Int, toast: CmuxToast, center: CmuxToastCenter) {
        self.serial = serial
        self.toast = toast
        self.center = center
    }

    /// Runs the action (button, Cmd-Z, automation) and ends the toast. A
    /// Details action is the toast's own (it shows the details in place) and
    /// never ends it: ``CmuxToastCenter/runAction(id:in:)`` toggles it.
    public func runAction() {
        guard !isDismissed, toast.action != nil, toast.action?.revealsDetails != true else { return }
        let action = onAction
        onAction = nil
        action?()
        center?.end(serial, .action)
    }

    /// Runs the prompt's second action and ends the toast.
    public func runSecondaryAction() {
        guard !isDismissed, toast.secondaryAction != nil else { return }
        let action = onSecondaryAction
        onSecondaryAction = nil
        onAction = nil
        action?()
        center?.end(serial, .action)
    }

    public func dismiss() {
        center?.end(serial, .closed)
    }

    func finish(_ reason: CmuxToastDismissReason) {
        guard !isDismissed else { return }
        isDismissed = true
        onAction = nil
        onSecondaryAction = nil
        let callback = onDismiss
        onDismiss = nil
        callback?(reason)
    }
}

extension CmuxToastCenter: CmuxToastStyleFollowing {
    /// A pick made on the store directly (not through ``pick(_:)``) restyles the toasts showing too.
    public func toastStyleDidChange(_ style: CmuxToastStyle) {
        redrawEveryWindow()
    }
}
