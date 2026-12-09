import AppKit
import CmuxNextDesign
import SwiftUI

/// The panel never becomes key (the composer keeps the keyboard), so its controls take the
/// first click.
final class LabFirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The floating trace inspector: a real `NSPanel` on Liquid Glass (`OverlaySurfaceView`:
/// `NSGlassEffectView` on macOS 26, the blur before it, opaque under Reduce Transparency).
/// It opens as a dropdown under its trigger, or as a drawer on the lab window's edge, and
/// never takes the keyboard from the composer.
final class ChiefTraceFloatingPanel: NSObject {
    private let panel: NSPanel
    private let surface: OverlaySurfaceView
    private let hosting: LabFirstMouseHostingView<LabTraceInspectorView>
    private var clickMonitor: Any?
    private var isDrawer = false
    private var shownTraceID: UUID?
    /// The click that just closed the dropdown, on screen: when it landed on the dropdown's own
    /// trigger, that click does not open it again.
    private var dismissed: (point: NSPoint, trigger: NSRect?, at: TimeInterval)?
    /// The open dropdown's trigger, on screen.
    private var shownAnchor: NSRect?
    private var closeGeneration = 0

    private static let dropdownSize = NSSize(width: 340, height: 380)
    private static let drawerWidth: CGFloat = 340

    init(store: ChiefThinkingBurstLabStore) {
        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.dropdownSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        hosting = LabFirstMouseHostingView(rootView: LabTraceInspectorView(store: store, onClose: {}))
        hosting.translatesAutoresizingMaskIntoConstraints = false

        surface = CmuxNextDesign.Glass.makeOverlayPanel(content: nil, cornerRadius: 16, interactive: true, tone: .neutral)
        surface.samplesBehindWindow = true
        surface.contentView.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: surface.contentView.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: surface.contentView.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: surface.contentView.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: surface.contentView.bottomAnchor),
        ])

        super.init()
        hosting.rootView = LabTraceInspectorView(store: store, onClose: { [weak self] in
            self?.close()
        })
        panel.contentView = surface
    }

    var isVisible: Bool { panel.isVisible }

    func show(_ request: LabInspectorRequest, over parent: NSWindow) {
        let uptime = ProcessInfo.processInfo.systemUptime
        let closedByOwnTrigger: Bool = {
            guard let dismissed, !request.isDrawer, uptime - dismissed.at < 0.5,
                  let trigger = dismissed.trigger, let anchor = request.anchor else { return false }
            // The closing click landed on the open dropdown's trigger, and this request comes from
            // that trigger (5pt of slack: its hit area).
            return trigger.insetBy(dx: -5, dy: -5).contains(dismissed.point)
                && anchor.insetBy(dx: -5, dy: -5).contains(dismissed.point)
        }()
        dismissed = nil
        if closedByOwnTrigger { return }
        if panel.isVisible, isDrawer, request.isDrawer, shownTraceID == request.traceID, request.stepID == nil {
            close()
            return
        }

        let visible = (parent.screen ?? NSScreen.main)?.visibleFrame ?? parent.frame
        let target: NSRect
        let start: NSRect
        if request.isDrawer {
            let width = Self.drawerWidth
            let outside = parent.frame.maxX + 8 + width <= visible.maxX - 8
            if outside {
                target = NSRect(x: parent.frame.maxX + 8, y: parent.frame.minY + 12,
                                width: width, height: max(320, parent.frame.height - 24))
            } else {
                target = NSRect(x: parent.frame.maxX - width - 14, y: parent.frame.minY + 132,
                                width: width, height: max(320, parent.frame.height - 132 - 96))
            }
            start = target.offsetBy(dx: outside ? -18 : 18, dy: 0)
        } else {
            let size = Self.dropdownSize
            let anchor = request.anchor ?? NSRect(origin: NSEvent.mouseLocation, size: .zero)
            let x = min(max(visible.minX + 8, anchor.minX), visible.maxX - size.width - 8)
            var y = anchor.minY - 6 - size.height
            var opensDown = true
            if y < visible.minY + 8 {
                y = min(anchor.maxY + 6, visible.maxY - size.height - 8)
                opensDown = false
            }
            target = NSRect(x: x, y: y, width: size.width, height: size.height)
            start = target.offsetBy(dx: 0, dy: opensDown ? 8 : -8)
        }

        closeGeneration += 1
        panel.appearance = parent.appearance
        let wasVisible = panel.isVisible && isDrawer == request.isDrawer
        isDrawer = request.isDrawer
        shownTraceID = request.traceID
        shownAnchor = request.isDrawer ? nil : request.anchor
        installClickMonitor(request.isDrawer ? nil : parent)

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            panel.alphaValue = 1
            panel.setFrame(target, display: true)
            if panel.parent == nil { parent.addChildWindow(panel, ordered: .above) }
            panel.orderFront(nil)
            return
        }
        if !wasVisible {
            panel.alphaValue = 0
            panel.setFrame(start, display: true)
        }
        if panel.parent == nil { parent.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
        let duration = request.isDrawer ? 0.24 : 0.18
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            // A strong ease-out: the panel answers the click at once and settles.
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1)
            panel.animator().setFrame(target, display: true)
            panel.animator().alphaValue = 1
        }
    }

    func updateAppearance(_ appearance: NSAppearance?) {
        panel.appearance = appearance
    }

    /// Closes at once, with no fade: the lab window is closing, minimising or changing size.
    func closeNow() {
        installClickMonitor(nil)
        closeGeneration += 1
        finishClose(closeGeneration)
    }

    func close() {
        installClickMonitor(nil)
        guard panel.isVisible else { return }
        closeGeneration += 1
        let generation = closeGeneration
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            finishClose(generation)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in self?.finishClose(generation) }
        })
    }

    private func finishClose(_ generation: Int) {
        guard generation == closeGeneration else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.alphaValue = 1
    }

    /// A dropdown closes on a click anywhere outside it; the drawer stays until it is closed.
    private func installClickMonitor(_ parent: NSWindow?) {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
        guard parent != nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, event.window !== self.panel else { return event }
            let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
            self.dismissed = (point, self.shownAnchor, ProcessInfo.processInfo.systemUptime)
            self.close()
            return event
        }
    }
}
