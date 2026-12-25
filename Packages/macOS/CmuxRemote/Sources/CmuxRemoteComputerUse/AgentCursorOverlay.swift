// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CmuxAgentCursorKit
import QuartzCore

/// The agent cursor (cursor.rs): one click-through, non-activating panel per screen an agent
/// session acts on, on every Space and over full-screen apps. It draws the one shared agent
/// cursor (``AgentCursorKite``, also drawn by browser use in the cmux app): the blue kite with
/// the agent's name, and every interaction where it happens:
///
/// - move: the pointer glides there (spring motion, `GlideMotion`);
/// - click: one ripple per click (two for a double click), a dashed ring for a right click;
/// - typing: a caption with what is typed (shortened; no secret in full) and a caret;
/// - keys: the combo as key caps (⌘ ⇧ S);
/// - scroll: chevrons that run in the scroll's direction;
/// - drag: a trail from the start to the end, the pointer gliding along it;
/// - look (a screenshot or tree read): corner brackets frame the window looked at.
///
/// Each step also names itself in a chip under the agent's name ("Double-click", "Scroll").
/// The real pointer never moves. Agents never see the cursor in their screenshots: a display
/// capture leaves out this process's windows (ScreenCapture's own-process filter) and a window
/// capture shows only the target window. The person's own screen recordings and screen sharing
/// do show it, as they show a person's pointer.
///
/// Every layer draws at its screen's pixel density (`contentsScale`, set on every layer the
/// overlay makes, when it is made), so paths and text stay sharp on Retina.
///
/// Motion follows the app's cursor switches (``CursorMotionSettings``, from the host's config)
/// and macOS Reduce Motion: with animation off every change applies at once and nothing pulses.
@MainActor
final class AgentCursorOverlay {
    /// As in Codex, a cursor stays while its session's Computer Use is active, however long the
    /// agent thinks between actions: only the engine's `hide` (the turn, session or process ended,
    /// a grant was revoked) or a refusal that ends the session (the person's Stop) takes it away
    /// (cursor.rs `Lifecycle`). These are only display times of a cursor that already ended:
    /// the Stopped caption, then the fade.
    static let endedCaptionHold: TimeInterval = 2.4
    /// How long Show Cursor shows the cursor of a session that already ended.
    static let spotlightHold: TimeInterval = 4
    /// #0A84FF, cursor.rs `CMUX_BLUE`.
    static let blue = AgentCursorKite.blue

    var motion = CursorMotionSettings()
    /// `showCursor` off: events are ignored and every cursor hides.
    var enabled = true {
        didSet { if !enabled { hideAll() } }
    }
    private var cursors: [String: SessionCursor] = [:]
    /// Where each session's cursor last was (AppKit points) and its label, for Show Cursor after
    /// the cursor hid.
    private var lastSeen: [String: (tip: CGPoint, label: String)] = [:]
    private let reduceMotion: () -> Bool
    /// The screens' frames (AppKit points) and pixel densities: NSScreen's, or a test's.
    private let screens: @MainActor () -> [AgentCursorScreen]
    /// A real, invisible (alpha 0, 1 x 1 point, click-through) window ordered in from the start: a
    /// panel that was never ordered in has no window-server window, so ScreenCaptureKit would not
    /// list this process. With it, a display capture that leaves out this process's windows
    /// (`ScreenCapture`) always finds the process, and so also leaves out a cursor or approval
    /// panel that first appears during the capture.
    private let anchor = SessionCursor.makePanel(root: CALayer())

    init(reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
         screens: @escaping @MainActor () -> [AgentCursorScreen] = AgentCursorScreen.current) {
        self.reduceMotion = reduceMotion
        self.screens = screens
        anchor.alphaValue = 0
        anchor.ignoresMouseEvents = true
        anchor.setFrame(CGRect(x: 0, y: 0, width: 1, height: 1), display: false)
        anchor.orderFrontRegardless()
    }

    private var animates: Bool { motion.animates(reduceMotion: reduceMotion()) }

    private func primaryHeight() -> CGFloat {
        let current = screens()
        return (current.first { $0.frame.origin == .zero } ?? current.first)?.frame.height ?? 0
    }

    func show(_ event: AgentCursorEvent) {
        if event.kind == .hide {
            cursors.removeValue(forKey: event.session)?.close(animated: false, speed: motion.speed)
            lastSeen.removeValue(forKey: event.session)
            return
        }
        guard enabled else { return }
        let cursor = cursors[event.session] ?? makeCursor(session: event.session)
        cursors[event.session] = cursor
        cursor.label = event.label
        let geometry = AgentCursorGeometry(primaryHeight: primaryHeight())
        let animated = animates
        cursor.apply(event, geometry: geometry, animated: animated, speed: motion.speed)
        if let tip = cursor.currentTip { lastSeen[event.session] = (tip, event.label) }
        // Any event of an active session keeps its cursor up (a pending hide is a session that
        // ended and came back); a refusal that ends the session shows its caption, then hides.
        if event.ends {
            armHide(cursor, session: event.session, after: Self.endedCaptionHold)
        } else {
            cursor.cancelHide()
        }
    }

    private func armHide(_ cursor: SessionCursor, session: String, after seconds: TimeInterval) {
        cursor.armHide(after: seconds) { [weak self] in
            guard let self, self.cursors[session] === cursor else { return }
            self.cursors.removeValue(forKey: session)?.close(animated: self.animates, speed: self.motion.speed)
        }
    }

    /// Show Cursor (the menu bar): rings spread from the session's cursor where it is, or where
    /// it last was if it hid, so the person finds it. False when the session never showed one.
    @discardableResult
    func spotlight(session: String) -> Bool {
        guard enabled else { return false }
        let cursor: SessionCursor
        var ended = false
        if let shown = cursors[session] {
            cursor = shown
        } else if let last = lastSeen[session] {
            ended = true
            cursor = makeCursor(session: session)
            cursor.label = last.label
            cursor.glide(to: last.tip, animated: false, speed: motion.speed)
            cursors[session] = cursor
        } else {
            return false
        }
        cursor.spotlight(animated: animates, speed: motion.speed, primaryHeight: primaryHeight())
        // A live session's cursor stays; one that ended shows only for the spotlight.
        if ended { armHide(cursor, session: session, after: Self.spotlightHold) }
        return true
    }

    private func makeCursor(session: String) -> SessionCursor {
        let cursor = SessionCursor()
        cursor.screens = screens
        return cursor
    }

    func hideAll() {
        for cursor in cursors.values { cursor.close(animated: false, speed: motion.speed) }
        cursors.removeAll()
    }

    var sessionCount: Int { cursors.count }

    static func render(_ events: [AgentCursorEvent], label: String, size: CGSize, scale: CGFloat,
                       backdrop: [(CGRect, NSColor)] = []) -> CGImage? {
        render(events, label: label, size: size, scale: scale, backdrop: backdrop) { _ in }
    }

    /// Draws one cursor after `events` (desktop points in a `size`-point space, top-left origin)
    /// into an image at `scale`, over a plain backdrop, with no window and no animation: the same
    /// layers the overlay shows, for tests and the detail catalog.
    fileprivate static func render(_ events: [AgentCursorEvent], label: String, size: CGSize, scale: CGFloat,
                                   backdrop: [(CGRect, NSColor)] = [], then extra: (SessionCursor) -> Void) -> CGImage? {
        let cursor = SessionCursor(offscreen: CGRect(origin: .zero, size: size), scale: scale)
        cursor.label = label
        let geometry = AgentCursorGeometry(primaryHeight: size.height)
        for event in events { cursor.apply(event, geometry: geometry, animated: false, speed: 1) }
        extra(cursor)
        let width = Int(size.width * scale), height = Int(size.height * scale)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        for (rect, color) in backdrop {
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: rect.minX, y: size.height - rect.maxY, width: rect.width, height: rect.height))
        }
        cursor.draw(in: context)
        cursor.close(animated: false, speed: 1)
        return context.makeImage()
    }

    /// The Show Cursor spotlight drawn offscreen (no animation: the rings at full size).
    static func renderSpotlight(label: String, size: CGSize, scale: CGFloat, at point: CGPoint,
                                backdrop: [(CGRect, NSColor)] = []) -> CGImage? {
        render([AgentCursorEvent(kind: .move, session: "s", label: label, at: point)], label: label, size: size,
               scale: scale, backdrop: backdrop) { $0.spotlight(animated: false, speed: 1, primaryHeight: size.height) }
    }

    /// A glide's trail drawn offscreen as a still: the cursor at the end of a move from `from`
    /// to `to` with its comet tail laid along the path as it looks halfway through fading.
    static func renderTrail(label: String, size: CGSize, scale: CGFloat, from: CGPoint, to: CGPoint,
                            backdrop: [(CGRect, NSColor)] = []) -> CGImage? {
        render([AgentCursorEvent(kind: .move, session: "s", label: label, at: from)], label: label, size: size,
               scale: scale, backdrop: backdrop) { cursor in
            let geometry = AgentCursorGeometry(primaryHeight: size.height)
            cursor.stillTrail(to: geometry.appKit(to))
        }
    }

    /// The scroll's main direction as an arrow.
    static func arrow(_ v: CGVector) -> String {
        if abs(v.dy) >= abs(v.dx) { return v.dy >= 0 ? "\u{2193}" : "\u{2191}" }
        return v.dx >= 0 ? "\u{2192}" : "\u{2190}"
    }
}

/// One session's cursor: its panel (on the screen it is on), hosting the shared agent cursor
/// (``AgentCursorKite``) in the screen's points, y up.
@MainActor
private final class SessionCursor {
    private var panel: NSPanel?
    /// The panel view's layer: the screen, its origin at the screen's bottom-left.
    private let host = CALayer()
    private let kite: AgentCursorKite
    /// The tip, in AppKit screen points.
    private var tip: CGPoint?
    private var hideTimer: Timer?
    private let zOrder = AgentCursorZOrder.Tracker()
    /// The screens (the overlay's provider).
    var screens: @MainActor () -> [AgentCursorScreen] = AgentCursorScreen.current
    /// Drawn into an image instead of a panel (``AgentCursorOverlay/render``): this frame stands
    /// for the screen.
    private let offscreen: CGRect?
    /// The frame (AppKit screen points) of the screen the cursor is on.
    private var screenFrame: CGRect?
    var label: String {
        get { kite.label }
        set { kite.label = newValue }
    }

    init(offscreen: CGRect? = nil, scale: CGFloat = 2) {
        self.offscreen = offscreen
        kite = AgentCursorKite(yDown: false, scale: scale)
        host.masksToBounds = false
        host.addSublayer(kite.root)
    }

    private func local(_ point: CGPoint) -> CGPoint {
        guard let screenFrame else { return point }
        return CGPoint(x: point.x - screenFrame.minX, y: point.y - screenFrame.minY)
    }

    private func localRect(_ rect: CGRect) -> CGRect {
        guard let screenFrame else { return rect }
        return rect.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
    }

    /// Shows one event (AppKit points through `geometry`).
    func apply(_ event: AgentCursorEvent, geometry: AgentCursorGeometry, animated: Bool, speed: Double) {
        zOrder.note(event)
        let point = event.at.map { geometry.appKit($0) }
        switch event.kind {
        case .move:
            if let point { glide(to: point, animated: animated, speed: speed) }
        case .click:
            if let point { glide(to: point, animated: animated, speed: speed) }
            kite.ripple(button: event.button, count: event.count, animated: animated, speed: speed)
            kite.showChip(.text(AgentCursorEvent.clickTitle(button: event.button, count: event.count)))
        case .typing:
            if let point { glide(to: point, animated: animated, speed: speed) }
            kite.showChip(.typing(AgentCursorEvent.caption(event.text)), animated: animated, speed: speed)
        case .keys:
            if let point { glide(to: point, animated: animated, speed: speed) }
            kite.showChip(.keys(AgentCursorEvent.keyCaps(event.text)))
            kite.press(animated: animated, speed: speed)
        case .scroll:
            if let point { glide(to: point, animated: animated, speed: speed) }
            kite.scrollMarks(event.scroll, animated: animated, speed: speed)
            kite.showChip(.text(ComputerUseText.t("computerUse.cursor.scroll", "Scroll") + " " + AgentCursorOverlay.arrow(event.scroll)))
        case .drag:
            if let start = event.from.map({ geometry.appKit($0) }), let point {
                drag(from: start, to: point, animated: animated, speed: speed)
            }
            kite.showChip(.text(ComputerUseText.t("computerUse.cursor.drag", "Drag")))
        case .look:
            if let point { glide(to: point, animated: animated, speed: speed) }
            if screenFrame != nil, let rect = event.rect.map({ geometry.appKit($0) }) {
                kite.lookFrame(localRect(rect), animated: animated, speed: speed)
            }
            if animated { kite.pulse(speed: speed) }
            kite.showChip(.text(ComputerUseText.t("computerUse.cursor.looking", "Looking")))
        case .paused:
            if let point { glide(to: point, animated: animated, speed: speed) }
            kite.showChip(.alert(ComputerUseText.t("computerUse.cursor.paused", "Paused \u{00B7} you\u{2019}re in control"), .paused))
        case .refused:
            kite.showChip(.alert(AgentCursorEvent.caption(event.text, limit: 40), .refused))
            kite.shake(animated: animated, speed: speed)
        case .hide:
            break
        }
    }

    /// Draws the cursor's layers (their model state) into `context` (offscreen rendering).
    func draw(in context: CGContext) {
        host.render(in: context)
    }

    // MARK: Motion

    /// Moves the panel to the screen that holds `point` (AppKit screen points). False when no
    /// screen holds it.
    private func enterScreen(of point: CGPoint) -> Bool {
        let screens = self.screens()
        let frame: CGRect
        if let offscreen {
            frame = offscreen
        } else {
            guard let hit = AgentCursorGeometry.screen(containing: point, in: screens.map(\.frame)) else { return false }
            frame = hit
        }
        if offscreen == nil {
            let panel = self.panel ?? Self.makePanel(root: host)
            self.panel = panel
            if screenFrame != frame { panel.setFrame(frame, display: false) }
        }
        if screenFrame != frame {
            // A new screen: the cursor appears there, it does not travel from the old one.
            screenFrame = frame
            tip = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            host.frame = CGRect(origin: .zero, size: frame.size)
            // Hand-made layers in a layer-hosting view are not scaled by AppKit: every layer draws
            // at the screen's pixel density (2 on Retina), not 1.
            if offscreen == nil { kite.scale = screens.first { $0.frame == frame }?.scale ?? 2 }
            CATransaction.commit()
        }
        return true
    }

    func glide(to point: CGPoint, animated: Bool, speed: Double) {
        guard enterScreen(of: point) else { return }
        let placed = tip != nil
        tip = point
        if placed {
            kite.glide(to: local(point), animated: animated, speed: speed)
        } else {
            kite.place(at: local(point))
        }
        zOrder.apply(to: panel)
    }

    /// The trail as a still (for renders): the cursor moves to `point` and the last stretch of
    /// its straight path shows, fading, behind it.
    func stillTrail(to point: CGPoint) {
        guard let from = tip else { return }
        glide(to: point, animated: false, speed: 1)
        kite.stillTrail(from: local(from))
    }

    /// A drag: a trail from `start` to `end` and the pointer gliding along it.
    func drag(from start: CGPoint, to end: CGPoint, animated: Bool, speed: Double) {
        glide(to: start, animated: animated, speed: speed)
        guard screenFrame != nil else { return }
        kite.drag(from: local(start), to: local(end), animated: animated, speed: speed)
        tip = end
    }

    /// The tip in AppKit screen points, once the cursor has been placed.
    var currentTip: CGPoint? { tip }

    /// Rings spread from the tip three times and the pointer squishes: "here I am".
    func spotlight(animated: Bool, speed: Double, primaryHeight: CGFloat) {
        guard let tip else { return }
        zOrder.noteSpotlight(desktopTip: CGPoint(x: tip.x, y: primaryHeight - tip.y), duration: AgentCursorOverlay.spotlightHold)
        zOrder.apply(to: panel)
        kite.spotlight(animated: animated, speed: speed)
        kite.showChip(.text(ComputerUseText.t("computerUse.cursor.here", "Here")))
    }

    // MARK: Lifetime

    func cancelHide() {
        hideTimer?.invalidate()
        hideTimer = nil
    }

    func armHide(after seconds: TimeInterval, _ hide: @escaping @MainActor () -> Void) {
        hideTimer?.invalidate()
        // The display time of a cursor whose session ended (its caption, a spotlight): one-shot.
        hideTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { hide() }
        }
    }

    func close(animated: Bool, speed: Double) {
        hideTimer?.invalidate(); hideTimer = nil; zOrder.stop()
        screenFrame = nil
        guard let panel else {
            kite.invalidate()
            return
        }
        self.panel = nil
        kite.fadeOut(animated: animated, speed: speed) { panel.orderOut(nil) }
    }

    static func makePanel(root: CALayer) -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = false
        panel.level = .normal
        panel.collectionBehavior = [.stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        // Visible to the person's screen recordings and sharing; agents' captures leave it out
        // through ScreenCapture's own-process filter, not through sharingType.
        panel.sharingType = .readOnly
        // A layer-hosting view: the layer first, then wantsLayer.
        let view = NSView()
        view.layer = root
        view.wantsLayer = true
        panel.contentView = view
        return panel
    }
}

/// A screen the overlay can draw on: its frame (AppKit points) and pixel density.
struct AgentCursorScreen: Equatable {
    var frame: CGRect
    var scale: CGFloat

    @MainActor static func current() -> [AgentCursorScreen] {
        NSScreen.screens.map { AgentCursorScreen(frame: $0.frame, scale: $0.backingScaleFactor) }
    }
}
