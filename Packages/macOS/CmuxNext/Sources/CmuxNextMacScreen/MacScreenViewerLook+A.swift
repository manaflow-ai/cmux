import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextWakeups
import Observation

/// Look A, "Quiet glass, picture first" (Leo 2026-11-21: "we need far better ui/ux for our stuff! our screen shared scren
/// look slike bad"): the picture takes the whole pane, letterboxed on the window's material; one 28 pt glass toolbar floats
/// over its top and fades out while live and idle; View | Control is a segmented control; control shows as a focus edge
/// and a corner pill; transient states are a small mark and one line, lasting ones a raised label with one primary button.
///
/// Look A's sizes and its glass.
@MainActor
enum MacScreenLookA {
    static let toolbarHeight: CGFloat = 28
    /// How long a live, idle toolbar stays before it fades out.
    static let idleDelay = Duration.milliseconds(2500)
    /// How long a stall lasts before the quiet Reconnecting pill shows (a short blip shows nothing): the pill's own
    /// hold, ``MacScreenPictureMark/reconnectingDelay``.
    static let outageMarkDelay = MacScreenPictureMark.reconnectingDelay
    /// The pane's top band that brings the toolbar back, at least.
    static let revealHeight: CGFloat = 40
    /// While this Mac controls the picture, only the pane's top edge brings the toolbar back (as a full-screen Mac's
    /// menu bar comes back), so the remote menu bar under the toolbar takes the pointer and its clicks.
    static let controlRevealHeight: CGFloat = 4
    static let edgeWidth: CGFloat = 2

    /// The chrome glass behind a floating toolbar or a pill: transient neutral glass, not interactive.
    static func glass(cornerRadius: CGFloat) -> NSView {
        let surface = Glass.makeOverlayPanel(cornerRadius: cornerRadius, interactive: false, tone: .neutralGlass(.transient))
        surface.translatesAutoresizingMaskIntoConstraints = true
        surface.autoresizingMask = [.width, .height]
        return surface
    }
}

extension MacScreenCard {
    /// A quiet card's loading mark: small and faint, as the terminal's status banner draws its own.
    static let quietMarkSide: CGFloat = 14
    static let quietMarkAlpha: CGFloat = 0.4

    /// A state that passes on its own (connecting, waiting): no action is asked of the person.
    var isTransient: Bool { RdUI.call("card.isTransient", ["card": rd]) as? Bool ?? false }
}

extension MacScreenColors {
    /// No fill: a quiet card has no surface.
    var noFill: NSColor { .clear }
}

extension MacScreenPaneModel {
    /// A live session stalled with its last picture still up: an outage, not an error.
    var outageOverPicture: Bool { RdUI.call("viewerLook.outageOverPicture", rdState()) as? Bool ?? false }

    /// The live state as Rust's `viewerLook.*` ops take it; `extra` adds the overlay's own (the pointer, a due mark).
    func rdState(_ extra: [String: Any] = [:]) -> [String: Any] {
        var state: [String: Any] = [
            "look": viewerLook.rawValue, "isLive": isLive, "hasFrame": hasFrame, "card": card?.rd ?? NSNull(),
            "stalled": session?.isStalled == true, "viewOnly": viewOnly, "capturesKeyboard": capturesKeyboard,
            "reveal": topBarReveal.rawValue, "keptShown": keepsToolbarShown,
        ]
        state.merge(extra) { $1 }
        return state
    }
}

/// The layer over the picture, a sibling of the video view (never inside it): fades a floating toolbar out while live and
/// idle, back in at the pane's top edge (``MacScreenViewerStyle/toolbarAutoHide``), and draws the picture marks
/// (``MacScreenViewerStyle/pictureMarks``). It takes no clicks; the input surface's mapping is untouched.
@MainActor
final class MacScreenViewerOverlay: MacScreenThemedView {
    private enum Mark: String { case none, controlling, viewOnly, reconnecting }

    private let model: MacScreenPaneModel
    /// Follows the model (``ObservationStream``); ends once the view is gone.
    private var watch: Task<Void, Never>?
    private let toolbar: MacScreenToolbarView
    private let edge = CALayer()
    private let pill = MacScreenPictureMark()
    /// The handle a hidden bar leaves at the top center (``MacScreenTopBarRules/handle``). It lives in the pane beside the
    /// toolbar, not in this overlay: the overlay takes no clicks, and a glass inside it blanked the picture in captures.
    private let handle = MacScreenTopBarHandle()
    /// The keyboard went to the other Mac when last seen (a release brings the bar back, ``MacScreenTopBarRules/releaseReveals``).
    private var wasCapturing = false
    /// The stats panel (``MacScreenQualityReadout/hud``), in the picture's bottom-left corner.
    private let statsPanel = MacScreenStatsPanel()
    private let hideTimer = DemandTimer(owner: "mac-screen.toolbar-hide")
    private let outageTimer = DemandTimer(owner: "mac-screen.outage-mark")
    private var tracking: NSTrackingArea?
    private(set) var revealZone = CGRect.zero
    private var toolbarRect = CGRect.zero
    private var paneBounds = CGRect.zero
    private var picture = CGRect.zero
    private var pointerAtTop = false
    private var toolbarShown = true
    private var toolbarFadeGeneration = 0
    private var outageMarkDue = false
    private var mark = Mark.none

    init(model: MacScreenPaneModel, toolbar: MacScreenToolbarView) {
        self.model = model
        self.toolbar = toolbar
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)
        edge.borderWidth = MacScreenLookA.edgeWidth
        edge.isHidden = true
        layer?.addSublayer(edge)
        pill.isHidden = true
        addSubview(pill)
        statsPanel.isHidden = true
        addSubview(statsPanel)
        handle.isHidden = true
        handle.onReveal = { [weak self] in self?.reveal() }
        track()
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The handle or a keyboard release brings the bar back, and it fades again after the idle delay.
    private func reveal() {
        hideTimer.cancel()
        showToolbar(true)
        sync()
    }

    /// The pane lays the overlay over itself: the picture's rect (for the marks) and the toolbar's (for its reveal band).
    func place(picture: CGRect, toolbar: CGRect, in bounds: CGRect) {
        if frame != bounds { frame = bounds }
        toolbarRect = toolbar
        paneBounds = bounds
        let zoneChanged = syncRevealZone()
        guard picture != self.picture || zoneChanged else { return }
        self.picture = picture
        needsLayout = true
    }

    /// The band that brings the toolbar back: the toolbar's rows and a margin, or only the top edge while this Mac
    /// controls a live picture (the remote Mac's menu bar is under the toolbar). True when it changed.
    @discardableResult
    private func syncRevealZone() -> Bool {
        let controlling = model.isLive && model.hasFrame && !model.viewOnly
        let height = controlling ? MacScreenLookA.controlRevealHeight : max(MacScreenLookA.revealHeight, toolbarRect.maxY + Metrics.space4)
        let zone = CGRect(x: 0, y: 0, width: paneBounds.width, height: height)
        guard zone != revealZone else { return false }
        revealZone = zone
        updateTrackingAreas()
        return true
    }

    override func colorsChanged() {
        edge.borderColor = colors.focus.cgColor
        super.colorsChanged()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            hideTimer.cancel()
            outageTimer.cancel()
            pointerAtTop = false
        }
        sync()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = nil
        guard model.viewerLook.style.toolbarAutoHide, !revealZone.isEmpty else { return }
        let area = NSTrackingArea(rect: revealZone, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        pointerAtTop = true
        sync()
    }

    override func mouseExited(with event: NSEvent) {
        pointerAtTop = false
        sync()
    }

    // MARK: State

    private func track() {
        // At once for the first frame (the gallery draws in this turn), then on each change.
        updateTrackingAreas()
        sync()
        let model = model
        watch = Task { [weak self] in
            for await _ in ObservationStream({
                _ = model.viewerLook
                _ = model.isLive
                _ = model.card
                _ = model.hasFrame
                _ = model.session?.isStalled
                _ = model.viewOnly
                _ = model.capturesKeyboard
                _ = model.qualityReadout
                _ = model.session?.stats
                _ = model.session?.preferences.showStats
                _ = model.session?.frameSize
                _ = model.topBarReveal
                _ = model.keepsToolbarShown
            }) {
                guard let self else { return }
                // The look may have turned auto-hide on or off; taking or giving up control moves the reveal band.
                if !syncRevealZone() { updateTrackingAreas() }
                sync()
            }
        }
    }

    /// The toolbar stays while the pane is not live, a card asks something, or the pointer is at the top; otherwise it
    /// fades out after ``MacScreenLookA/idleDelay`` (armed only in the key window: nothing runs in a gallery or test).
    private func sync() {
        let style = model.viewerLook.style
        let rules = model.topBarReveal.rules
        // ⌃⌥⎋ (or any release of the keyboard) brings a faded bar back: the person is leaving the other Mac's screen.
        let capturing = model.capturesKeyboard
        if wasCapturing, !capturing, rules.releaseReveals, style.toolbarAutoHide, !toolbarShown {
            wasCapturing = capturing
            reveal()
            return
        }
        wasCapturing = capturing
        let outage = model.outageOverPicture
        let pinned = RdUI.call("viewerLook.toolbarPinned", model.rdState(["outage": outage, "pointerAtTop": pointerAtTop])) as? Bool
        // The reveal's own pins: a bar that never hides, or one the person kept shown (Rust's rule reads them too once
        // the app FFI pin carries `viewerLook.topBar`; an older pin ignores the keys).
        let revealPins = !rules.autoHide || (rules.pin && model.keepsToolbarShown)
        if (pinned ?? true) || revealPins {
            hideTimer.cancel()
            showToolbar(true)
        } else if toolbarShown, !hideTimer.isScheduled, window?.isKeyWindow == true {
            scheduleHide()
        }
        if style.pictureMarks, outage, window != nil {
            if !outageMarkDue {
                outageTimer.scheduleIfIdle(after: MacScreenLookA.outageMarkDelay) { @MainActor [weak self] in
                    self?.outageMarkDue = true
                    self?.sync()
                }
            }
        } else {
            outageTimer.cancel()
            outageMarkDue = false
        }
        syncStatsPanel()
        let next = Mark(rawValue: RdUI.call("viewerLook.pictureMark", model.rdState([
            "outage": outage, "outageMarkDue": outageMarkDue,
        ])) as? String ?? "") ?? .none
        if next != mark {
            mark = next
            needsLayout = true
        }
    }

    /// The stats panel shows over a live picture while Show Stats is on, in the stats panel readout.
    private func syncStatsPanel() {
        guard model.qualityReadout == .hud, model.isLive, model.hasFrame, let session = model.session,
              session.preferences.showStats else {
            if !statsPanel.isHidden { statsPanel.isHidden = true }
            return
        }
        // The route is the toolbar's; the panel keeps to the numbers.
        let rows = MacScreenQualityReadout.rows(session.stats, frameSize: session.frameSize, path: "-")
        statsPanel.show(rows, strained: MacScreenQualityReadout.isStrained(session.stats))
        if statsPanel.isHidden { statsPanel.isHidden = false }
        needsLayout = true
    }

    private func scheduleHide() {
        hideTimer.schedule(after: MacScreenLookA.idleDelay) { @MainActor [weak self] in
            guard let self else { return }
            // A toolbar menu open, or the pointer back at the top unseen (the window was not key): keep it a while longer.
            if RunLoop.main.currentMode == .eventTracking || pointerInZone {
                scheduleHide()
                return
            }
            showToolbar(false)
        }
    }

    /// The pointer is in the reveal band, or on the shown toolbar (the control band is only the top edge).
    private var pointerInZone: Bool {
        guard let window else { return false }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return revealZone.contains(point) || (toolbarShown && toolbarRect.contains(point))
    }

    /// Fades the toolbar (alpha only, no layout change); a faded one is hidden so clicks reach the picture.
    private func showToolbar(_ shown: Bool) {
        syncHandle(barShown: shown)
        guard shown != toolbarShown else { return }
        toolbarShown = shown
        toolbarFadeGeneration &+= 1
        let gen = toolbarFadeGeneration
        let toolbar = toolbar
        if shown {
            toolbar.autoHidden = false
            Motion.overlays.animate(.fadeIn, in: toolbar, { toolbar.animator().alphaValue = 1 })
        } else {
            Motion.overlays.animate(.fadeOut, in: toolbar, { toolbar.animator().alphaValue = 0 }, completion: { [weak self] in
                guard let self, self.toolbarFadeGeneration == gen, !self.toolbarShown else { return }
                self.toolbar.autoHidden = true
            })
        }
    }

    /// The gallery draws the bar as the idle timer leaves it (faded, the handle up) without a key window.
    func fadeForGallery() {
        // The state the fade ends in, with no animation running (a capture mid-animation drew the pane blank).
        hideTimer.cancel()
        toolbarShown = false
        toolbarFadeGeneration &+= 1
        syncHandle(barShown: false)
        toolbar.autoHidden = true
        toolbar.alphaValue = 0
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// Whether the top-center handle shows now (tests).
    var handleShown: Bool { !handle.isHidden }

    /// Puts the handle in the pane right above the toolbar (the overlay's frame is the pane's bounds, so one rect serves).
    private func placeHandle() {
        guard !handle.isHidden, let pane = toolbar.superview else { return }
        if handle.superview !== pane { pane.addSubview(handle, positioned: .above, relativeTo: toolbar) }
        let size = MacScreenTopBarHandle.size
        handle.frame = CGRect(x: (paneBounds.width - size.width) / 2, y: Metrics.space1, width: size.width, height: size.height).integral
        handle.resolveColors()
    }

    /// The handle shows while the bar is hidden over a live picture, where the reveal has one.
    private func syncHandle(barShown: Bool) {
        let hidden = barShown || !model.topBarReveal.rules.handle || !model.viewerLook.style.toolbarAutoHide || !model.isLive
        guard handle.isHidden != hidden else { return }
        handle.isHidden = hidden
        if !hidden { placeHandle() }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let cornerRadius = model.viewerLook.style.pictureCornerRadius
        let isHidden = mark != .controlling || picture.isEmpty
        if edge.frame != picture || edge.cornerRadius != cornerRadius || edge.cornerCurve != .continuous || edge.isHidden != isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // Inside the picture's rect, so the picture and the pointer mapping never move.
            if edge.frame != picture { edge.frame = picture }
            if edge.cornerRadius != cornerRadius { edge.cornerRadius = cornerRadius }
            if edge.cornerCurve != .continuous { edge.cornerCurve = .continuous }
            if edge.isHidden != isHidden { edge.isHidden = isHidden }
            CATransaction.commit()
        }
        placeHandle()
        if !statsPanel.isHidden, !picture.isEmpty {
            let size = statsPanel.fittingSize
            let inset = Metrics.space4
            statsPanel.frame = CGRect(x: picture.minX + inset, y: picture.maxY - inset - size.height,
                                      width: size.width, height: size.height).integral
        }
        switch mark {
        case .none: pill.isHidden = true
        case .controlling: pill.show(.controlling)
        case .viewOnly: pill.show(.viewOnly)
        case .reconnecting: pill.show(.reconnecting)
        }
        guard !pill.isHidden, !picture.isEmpty else { pill.isHidden = true; return }
        let size = pill.fittingSize
        let inset = Metrics.space4
        pill.frame = CGRect(x: picture.maxX - inset - size.width, y: picture.maxY - inset - size.height,
                            width: size.width, height: size.height).integral
    }
}
