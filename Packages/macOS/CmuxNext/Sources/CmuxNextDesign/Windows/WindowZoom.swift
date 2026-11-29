public import AppKit
import CmuxNextDesignTokens

/// The Zoom toggle of a shell window (Window > Zoom, the green button, a titlebar double-click,
/// Ghostty's `toggle_maximize`, `cmux app zoom-window`) without AppKit's blocking animation.
///
/// `NSWindow.zoom(_:)` resizes with `setFrame(_:display:animate: true)`, which runs the whole
/// resize animation in a nested loop before it returns: the key's turn held the main thread about
/// 380 ms (every-action sweep, zoomWindow, macOS 27, light and STRESS), laying out the window at
/// every step, and no key or click was dispatched meanwhile. Here the zoom starts an animation on
/// the run loop (the window animator) and returns at once; the person's input keeps being
/// dispatched between its frames.
///
/// The toggle follows AppKit's: a window away from its standard frame zooms to it and remembers
/// where it was; a window at its standard frame goes back to the remembered frame. While a zoom
/// animates, its target is the window's frame for that decision (a second press reverses it) and
/// for ``isZoomed``. The resize goes through the panes Motion gate: with Reduce Motion or animations
/// off it happens at once.
///
/// A window keeps one and forwards to it. It is a class: with Reduce Motion or animations off the
/// gate runs the completion inside ``zoom(_:)``, and that completion ends the zoom on the same state
/// (``WindowZoomFinishing``). In a struct that was a second write inside the first, which Swift's
/// exclusivity check stops the app for.
///
/// ```swift
/// private let zoomState = WindowZoom()
/// override func zoom(_ sender: Any?) { if !zoomState.zoom(self) { super.zoom(sender) } }
/// override var isZoomed: Bool { zoomState.isZoomingIn ?? super.isZoomed }
/// ```
///
/// The toggle's state and decisions are cmux-design-core's `window.zoom*` ops (`src/window/zoom.rs`): this class
/// holds the state the ops return and does the AppKit part (the frames, the animation).
@MainActor
public final class WindowZoom {
    /// The ops' state: the frame to go back to, the running animation's target and standard frame, its generation.
    private var state = State()
    /// Whether the running animation ends at its standard frame (the ops' reply, kept with ``state``).
    public private(set) var isZoomingIn: Bool?

    public init() {}

    /// Zooms `window` (AppKit's toggle, ``WindowZoom``) and returns true; false for a full-screen or
    /// screenless window, which the caller hands to `super.zoom(_:)`.
    public func zoom(_ window: NSWindow) -> Bool {
        guard !window.styleMask.contains(.fullScreen), let screen = window.screen ?? NSScreen.main else { return false }
        let standard = window.delegate?.windowWillUseStandardFrame?(window, defaultFrame: screen.visibleFrame) ?? screen.visibleFrame
        guard let target = target(from: window.frame, standard: standard) else { return true }
        let generation = begin(to: target, standard: standard)
        let box = WindowZoomCompletion(window: window)
        // Keep the content display synchronized with each animated frame. The
        // asynchronous variant did not improve the same-harness pacing and
        // could leave a late content update behind the window motion.
        Motion.panes.animateTimed(.move, in: window.contentView, { window.animator().setFrame(target, display: true) },
                                  completion: { box.window?.windowZoomFinished(generation) })
        return true
    }

    /// Where a zoom moves a window now at `frame` (its running animation's target while one runs),
    /// given its standard frame; nil when it is at the standard frame with nothing to go back to.
    func target(from frame: NSRect, standard: NSRect) -> NSRect? {
        let request = Request(state: state, frame: .init(frame), standard: .init(standard))
        let reply: Reply = DesignCore().value("window.zoomTarget", request, else: unchanged)
        keep(reply)
        return reply.target?.rect
    }

    /// Records the animation that moves the window to `target` and returns its generation.
    func begin(to target: NSRect, standard: NSRect) -> Int {
        let request = Request(state: state, target: .init(target), standard: .init(standard))
        let reply: Reply = DesignCore().value("window.zoomBegin", request, else: unchanged)
        keep(reply)
        return reply.generation ?? state.generation
    }

    /// The animation of `finished` ended (a newer one may run).
    public func end(_ finished: Int) {
        keep(DesignCore().value("window.zoomEnd", Request(state: state, finished: finished), else: unchanged))
    }

    /// The neutral reply when an op gives none: the state as it is, no target, no new generation.
    private var unchanged: Reply {
        Reply(state: state, isZoomingIn: isZoomingIn, target: nil, generation: nil)
    }

    private func keep(_ reply: Reply) {
        state = reply.state
        isZoomingIn = reply.isZoomingIn
    }
}

/// The wire shapes of `window.zoom*` (`src/window/zoom.rs`).
extension WindowZoom {
    nonisolated struct Frame: Codable, Sendable {
        var x, y, width, height: Double

        init(_ rect: NSRect) {
            (x, y, width, height) = (rect.origin.x, rect.origin.y, rect.size.width, rect.size.height)
        }

        var rect: NSRect { NSRect(x: x, y: y, width: width, height: height) }
    }

    nonisolated struct State: Codable, Sendable {
        var userFrame: Frame?
        var animatingTo: Frame?
        var animatingStandard: Frame?
        var generation = 0
    }

    nonisolated struct Request: Encodable, Sendable {
        var state: State
        var frame: Frame?
        var target: Frame?
        var standard: Frame?
        var finished: Int?

        init(state: State, frame: Frame? = nil, target: Frame? = nil, standard: Frame? = nil, finished: Int? = nil) {
            (self.state, self.frame, self.target, self.standard, self.finished) = (state, frame, target, standard, finished)
        }
    }

    nonisolated struct Reply: Decodable, Sendable {
        var state: State
        var isZoomingIn: Bool?
        var target: Frame?
        var generation: Int?
    }
}
