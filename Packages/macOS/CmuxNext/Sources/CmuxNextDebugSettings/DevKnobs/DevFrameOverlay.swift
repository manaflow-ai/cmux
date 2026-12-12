#if DEBUG
import AppKit
import CmuxNextControl
import CmuxNextDesign
import CmuxNextWakeups
import os

/// Debug Settings > Dev Knobs > Frame Time Overlay in a DEV build: a small panel over the key window's
/// top-right corner with frames per second and the p50 and p95 frame time of the last 120 display-link
/// ticks of the main thread (``DevFrameStats``). It never takes the mouse, the keys or activation.
///
/// The same sampler serves `log.render`: while that level is set, each tick that came later than twice the
/// refresh logs one line (`dev-knobs.render`). The sampler runs only while either is on.
@MainActor
final class DevFrameOverlay {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "dev-knobs.render")
    /// Ticks between two redraws of the text (about four a second at 60 Hz).
    private static let ticksPerRender = 15

    private lazy var client = FrameClient(owner: "dev-knobs.frame-overlay", isAnimation: false, on: .app) { [weak self] tick in
        self?.tick(tick) ?? false
    }
    private var stats = DevFrameStats()
    private var last: CFTimeInterval = 0
    private var ticksSinceRender = 0
    private var shows = false
    private var renderLog: String?
    private var panel: NSPanel?
    private var label: NSTextField?

    /// Whether the overlay is on.
    var isShown: Bool { shows }

    /// The plan's `app.fps_overlay` and `app.logs.render`.
    func apply(overlay: Bool, renderLog: String?) {
        shows = overlay
        self.renderLog = renderLog
        let samples = overlay || renderLog != nil
        if samples, !client.isActive {
            last = 0
            stats.reset()
            client.activate()
        } else if !samples, client.isActive {
            client.deactivate()
        }
        if overlay {
            show()
        } else {
            panel?.orderOut(nil)
        }
    }

    /// The overlay's numbers now (`debug.dev_knobs`).
    func summaryJSON() -> [String: Double]? {
        stats.summary.map { ["fps": $0.fps, "p50_ms": $0.p50, "p95_ms": $0.p95] }
    }

    private func tick(_ tick: FrameTick) -> Bool {
        if last > 0 {
            let ms = (tick.timestamp - last) * 1_000
            stats.add(ms)
            if let renderLog, let refresh = tick.refreshInterval, refresh > 0, ms > refresh * 2_000 {
                let budget = refresh * 1_000
                if renderLog == "info" {
                    Self.logger.info("frame took \(ms, format: .fixed(precision: 1), privacy: .public) ms (refresh \(budget, format: .fixed(precision: 1), privacy: .public) ms)")
                } else {
                    Self.logger.debug("frame took \(ms, format: .fixed(precision: 1), privacy: .public) ms (refresh \(budget, format: .fixed(precision: 1), privacy: .public) ms)")
                }
            }
        }
        last = tick.timestamp
        ticksSinceRender += 1
        if shows, ticksSinceRender >= Self.ticksPerRender {
            ticksSinceRender = 0
            render()
        }
        return true
    }

    private func show() {
        if panel == nil { makePanel() }
        render()
        panel?.orderFrontRegardless()
    }

    private func render() {
        guard let panel, let label else { return }
        label.stringValue = stats.summary.map { DevKnobsStrings.frameLine(fps: $0.fps, p50: $0.p50, p95: $0.p95) }
            ?? DevKnobsStrings.frameWaiting
        label.sizeToFit()
        let size = NSSize(width: label.frame.width + 16, height: label.frame.height + 8)
        label.setFrameOrigin(NSPoint(x: 8, y: 4))
        let target = NSApp.keyWindow.flatMap { $0 is NSPanel ? nil : $0 } ?? NSApp.mainWindow
        let anchor = target?.frame ?? NSScreen.main?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: anchor.maxX - size.width - 12, y: anchor.maxY - size.height - 40,
                              width: size.width, height: size.height), display: true)
    }

    private func makePanel() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 24),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        let content = NSView()
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.7).cgColor
        content.layer?.cornerRadius = 6
        panel.contentView = content
        let label = NSTextField(labelWithString: "")
        label.font = Typography.system(.monospacedDigit, size: TypeScale.detail, weight: TypeScale.emphasis)
        label.textColor = .white
        content.addSubview(label)
        self.panel = panel
        self.label = label
    }
}
#endif
