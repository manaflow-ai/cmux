#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextRemoteLayer
import CmuxNextWakeups

/// `debug.page_reveal {action}` (DEBUG and bench builds): takes the main window off the screen and back without
/// activating the app, as a switch to another app and back does, and samples the window's remote page layers
/// (`CALayerHost`, a Chromium page's compositor output, in tree or layer hosted) on every frame of the main display from
/// the first action to the end (a ``FrameClient``, no timer; it stops at `samples`, or by itself after
/// ``maximumRun``).
///
/// Actions: `hide` (`NSApp.hide`), `show` (`NSApp.unhideWithoutActivation`), `cover` (an opaque window of this app
/// ordered over the main window, so it is occluded while the app keeps its windows) and `uncover`, `samples` (the
/// sampling so far and its summary; it stops the sampler), `front` (the main window above every other app's windows,
/// `orderFrontRegardless`, still without activating: a host whose screen another app's window fills). Every reply
/// carries `occluded` (the window's occlusion state lacks `.visible`) and `hidden` (`NSApp.isHidden`).
///
/// The summary, `reveal`: the remote layers' context ids when the window left the screen, when it was visible again,
/// and `replaced_ms`, how long after it was visible again those ids were replaced (null: never). A page whose
/// compositor went away while hidden has a dead context in its `CALayerHost`, so the page shows only its background
/// until the new compositor's first frame swaps a new id in: `replaced_ms` is that blank time on screen. A page that
/// kept its compositor keeps its ids (`replaced_ms` null).
///
/// The App's control route owns one instance; replies are plain Foundation values (the route makes them the socket's
/// JSON).
@MainActor
public final class CEFPageRevealProbe {
    /// The longest a sampler runs without a `samples` call.
    static let maximumRun: Duration = .seconds(600)
    private var sampler: Sampler?
    private var cover: NSWindow?

    public init() {}

    /// Runs `action` on the app's main window (the sampled window once sampling started).
    public func run(action: String) -> [String: Any] {
        let app = NSApplication.shared
        guard let window = sampler?.window ?? Self.mainWindow() else { return ["error": "no main window"] }
        switch action {
        case "hide", "cover":
            sampler?.stop()
            let started = Sampler(window: window)
            sampler = started
            started.mark(action)
            if action == "hide" {
                app.hide(nil)
            } else {
                let made = NSWindow(contentRect: window.frame.insetBy(dx: -20, dy: -20), styleMask: .borderless,
                                    backing: .buffered, defer: false)
                made.isReleasedWhenClosed = false
                // Any opaque fill: the cover only has to occlude the window.
                made.backgroundColor = .windowBackgroundColor
                made.isOpaque = true
                made.hasShadow = false
                made.ignoresMouseEvents = true
                made.level = window.level
                made.animationBehavior = .none
                made.order(.above, relativeTo: window.windowNumber)
                cover = made
            }
        case "show":
            sampler?.mark(action)
            app.unhideWithoutActivation()
        case "uncover":
            sampler?.mark(action)
            cover?.orderOut(nil)
            cover = nil
        case "front":
            window.orderFrontRegardless()
        case "samples":
            guard let running = sampler else { return ["samples": NSNull()] }
            let report = running.report()
            running.stop()
            sampler = nil
            return ["samples": report]
        default:
            return ["error": "unknown action \(action)"]
        }
        sampler?.sample()
        return ["action": action, "occluded": !window.occlusionState.contains(.visible), "hidden": app.isHidden]
    }

    private static func mainWindow() -> NSWindow? {
        let app = NSApplication.shared
        return app.mainWindow ?? app.windows.first { $0.isVisible && $0.canBecomeMain && $0.contentView != nil }
    }

    /// Every remote layer (`CALayerHost`, any size: Chromium's has no bounds of its own) in the window's layer tree,
    /// by context id; 0 ids are left out.
    static func remoteContextIDs(in window: NSWindow) -> [UInt32] {
        guard let root = window.contentView?.superview?.layer ?? window.contentView?.layer else { return [] }
        var ids: [UInt32] = []
        var stack: [CALayer] = [root]
        while let layer = stack.popLast() {
            if let host = layer as? CALayerHost, host.contextId != 0 { ids.append(host.contextId) }
            stack.append(contentsOf: layer.sublayers ?? [])
        }
        return ids.sorted()
    }

    /// One sampling run: a sample on every frame of the main display (``FrameScheduler/app``, which keeps ticking
    /// while the window is hidden or covered), kept when the window's visibility or its remote layers changed.
    @MainActor
    private final class Sampler {
        struct Sample {
            var ms: Double
            var visible: Bool
            var hidden: Bool
            var ids: [UInt32]
        }

        let window: NSWindow
        private let start = ContinuousClock.now
        private lazy var client = FrameClient(owner: "debug.page_reveal", isAnimation: false, on: .app) { [weak self] _ in
            self?.sample()
            return self != nil
        }
        private let expiry = DemandTimer(owner: "debug.page_reveal.expiry")
        private var samples: [Sample] = []
        private var marks: [(name: String, ms: Double)] = []
        private var ticks = 0

        init(window: NSWindow) {
            self.window = window
            client.activate()
            expiry.schedule(after: CEFPageRevealProbe.maximumRun) { @MainActor [weak self] in self?.stop() }
            sample()
        }

        private var now: Double { Double((ContinuousClock.now - start) / .microseconds(1)) / 1000 }

        func mark(_ name: String) {
            marks.append((name, now))
        }

        /// One sample, kept when the window's visibility or its remote layers changed.
        func sample() {
            ticks += 1
            let next = Sample(ms: now, visible: window.occlusionState.contains(.visible),
                              hidden: NSApplication.shared.isHidden, ids: CEFPageRevealProbe.remoteContextIDs(in: window))
            if let last = samples.last, last.visible == next.visible, last.hidden == next.hidden, last.ids == next.ids {
                return
            }
            samples.append(next)
        }

        func stop() {
            client.deactivate()
            expiry.cancel()
        }

        func report() -> [String: Any] {
            func ids(_ list: [UInt32]) -> [Double] { list.map(Double.init) }
            // The ids on screen before the window left, and the first visible sample after the last show.
            let leftAt = marks.first { $0.name == "hide" || $0.name == "cover" }?.ms ?? 0
            let shownAt = marks.last { $0.name == "show" || $0.name == "uncover" }?.ms
            let before = samples.last { $0.ms <= leftAt && $0.visible }?.ids ?? samples.first?.ids ?? []
            var reveal: [String: Any] = ["ids_before": ids(before)]
            if let shownAt, let visible = samples.first(where: { $0.ms >= shownAt && $0.visible }) {
                let replaced = samples.first { $0.ms >= visible.ms && $0.ids != visible.ids }
                reveal["visible_ms_after_show"] = visible.ms - shownAt
                reveal["ids_visible"] = ids(visible.ids)
                reveal["ids_last"] = ids(samples.last?.ids ?? [])
                if let replaced { reveal["replaced_ms"] = replaced.ms - visible.ms } else { reveal["replaced_ms"] = NSNull() }
                reveal["kept_ids"] = !before.isEmpty && Set(before).isSubset(of: Set(samples.last?.ids ?? []))
            }
            return [
                "ticks": Double(ticks),
                "marks": marks.map { ["name": $0.name, "ms": $0.ms] as [String: Any] },
                "changes": samples.map { sample in
                    ["ms": sample.ms, "visible": sample.visible, "hidden": sample.hidden, "ids": ids(sample.ids)] as [String: Any]
                },
                "reveal": reveal,
            ]
        }
    }
}
#endif
