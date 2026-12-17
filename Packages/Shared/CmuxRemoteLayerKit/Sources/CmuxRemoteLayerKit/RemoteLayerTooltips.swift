import AppKit

/// Tooltips for a helper's views (`toolTip`, SwiftUI's `.help`), shown by the SDK in a small window of the helper's
/// own, over the pane where the person's pointer rests.
///
/// AppKit's tooltip manager is not used: it is private, it starts from tracking rects the window server drives (which
/// never fire in the helper's window: the real pointer is over cmux's), and it places the tip by the real pointer
/// through calls no helper can stand in for. The SDK knows the pointer cmux sends and the pane's place on screen, as
/// it does for a menu, so it does what the manager does with public API: the words come from the views
/// (``RemoteLayerTooltipSource``), the tip shows once the pointer has rested for the system's tooltip delay, and it
/// goes when the pointer leaves the tip's area, on a click, a key or a scroll, when the pane moves, loses the keyboard
/// or is hidden, and after ``Timing/lifetime``.
///
/// Nothing runs per pointer move but a clock read: the words are looked up when the pointer has rested, so a pointer
/// crossing the pane costs no frames.
@MainActor
final class RemoteLayerTooltips {
    struct Timing: Equatable {
        /// How long the pointer rests before a tip shows.
        var initial: TimeInterval
        /// The rest before the next tip while tips are showing (the pointer moved from one control to the next).
        var warm: TimeInterval = 0.25
        /// How long after a tip went the next one still comes after ``warm``.
        var warmFor: TimeInterval = 1
        /// How long a tip stays while the pointer rests on its area.
        var lifetime: TimeInterval = 10

        /// AppKit's own delay: the `NSInitialToolTipDelay` default in milliseconds when a person set it, else 1.5 s.
        static var system: Timing {
            let set = UserDefaults.standard.object(forKey: "NSInitialToolTipDelay") as? NSNumber
            return Timing(initial: set.map { max($0.doubleValue / 1000, 0.05) } ?? 1.5)
        }
    }

    var timing: Timing
    /// The words at a window point (``RemoteLayerTooltipSource``).
    var resolve: @MainActor (NSWindow, NSPoint) -> RemoteLayerTooltipHit?
    /// Shows a tip with the pointer's place on screen, or takes it away (nil).
    var present: @MainActor (RemoteLayerTooltipHit?, NSPoint) -> Void
    /// The tip on screen now.
    private(set) var shown: RemoteLayerTooltipHit?

    private let now: @MainActor () -> TimeInterval
    /// Runs a block once, after a delay.
    private let schedule: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private weak var window: NSWindow?
    private var point = NSPoint.zero
    private var screenPoint = NSPoint.zero
    private var hasPointer = false
    private var lastMove: TimeInterval = 0
    /// A rest check is scheduled; bumped to drop the ones scheduled before a dismissal.
    private var armed = false
    private var generation = 0
    /// Counts tips shown, so a tip's lifetime ends that showing of it only.
    private var showing = 0
    private var lastHidden: TimeInterval?
    /// The area whose tip a click, a key or its lifetime took away: no tip there until the pointer has left it.
    private var spent: NSRect?
    /// No tips for now: a tracking loop has the pointer, a button is down, or the pane is not the person's to see.
    var suspended = false {
        didSet { if suspended, !oldValue { dismiss() } }
    }

    init(timing: Timing = .system,
         now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         schedule: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, block in
             // main-proof: a block queued on the main queue runs on the main thread
             DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(block) }
         },
         resolve: @escaping @MainActor (NSWindow, NSPoint) -> RemoteLayerTooltipHit?,
         present: @escaping @MainActor (RemoteLayerTooltipHit?, NSPoint) -> Void) {
        self.timing = timing
        self.now = now
        self.schedule = schedule
        self.resolve = resolve
        self.present = present
    }

    /// The pointer moved to `point` of `window` (window coordinates), `screen` on screen.
    func moved(in window: NSWindow, to point: NSPoint, screen: NSPoint) {
        self.window = window
        self.point = point
        screenPoint = screen
        hasPointer = true
        lastMove = now()
        if let spent, !spent.contains(screen) { self.spent = nil }
        if let shown {
            // Inside its area the tip stays where it showed, as AppKit's does.
            if shown.area.contains(screen) { return }
            hide()
        }
        arm(after: delay)
    }

    /// The pointer left the pane.
    func exited() {
        hasPointer = false
        dismiss()
    }

    /// A click, a key or a scroll: the tip goes, and its area shows none until the pointer has left it.
    func acted() {
        if hasPointer, !suspended, let window {
            spent = shown?.area ?? resolve(window, point)?.area
        }
        dismiss()
    }

    /// Takes the tip away and forgets the rest so far: the pane moved, lost the keyboard or is hidden.
    func dismiss() {
        generation += 1
        armed = false
        if shown != nil { hide() }
    }

    private var delay: TimeInterval {
        if let lastHidden, now() - lastHidden <= timing.warmFor { return timing.warm }
        return timing.initial
    }

    private func arm(after wait: TimeInterval) {
        guard !armed, !suspended else { return }
        armed = true
        let generation = generation
        schedule(wait) { [weak self] in
            guard let self, self.generation == generation else { return }
            self.armed = false
            self.rested()
        }
    }

    /// A rest check came due: show the tip if the pointer has rested long enough, else wait for the rest of it.
    private func rested() {
        guard hasPointer, !suspended, shown == nil, let window else { return }
        let wait = self.delay
        let rest = now() - lastMove
        if rest + 0.001 < wait {
            arm(after: wait - rest)
            return
        }
        guard let hit = resolve(window, point), hit.area != spent else { return }
        shown = hit
        present(hit, screenPoint)
        showing += 1
        let showing = showing
        schedule(timing.lifetime) { [weak self] in
            guard let self, self.showing == showing, self.shown == hit else { return }
            self.spent = hit.area
            self.hide()
        }
    }

    private func hide() {
        shown = nil
        lastHidden = now()
        present(nil, .zero)
    }
}

/// The window a tip shows in: the system's tooltip look (its material and font), at the help-tag window level, taking
/// no clicks and never the keyboard. It belongs to the helper's process, as its menus do.
@MainActor
final class RemoteLayerTooltipPanel {
    private var panel: NSPanel?
    private let label = NSTextField(wrappingLabelWithString: "")
    static let padding = NSSize(width: 6, height: 3)
    /// A tip wraps past this width, as the system's do.
    static let maxWidth: CGFloat = 340

    /// The tip's window, while one shows (tests).
    var window: NSWindow? { panel?.isVisible == true ? panel : nil }
    var text: String? { window == nil ? nil : label.stringValue }

    func show(_ text: String, pointer: NSPoint) {
        let panel = panel ?? make()
        self.panel = panel
        label.stringValue = text
        let wrap = Self.maxWidth - Self.padding.width * 2
        label.preferredMaxLayoutWidth = wrap
        let fit = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: wrap, height: 10_000)) ?? label.fittingSize
        let size = NSSize(width: ceil(fit.width) + Self.padding.width * 2, height: ceil(fit.height) + Self.padding.height * 2)
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        panel.setFrame(Self.frame(size: size, pointer: pointer, screen: screen?.visibleFrame), display: true)
        label.frame = NSRect(x: Self.padding.width, y: Self.padding.height, width: size.width - Self.padding.width * 2,
                             height: size.height - Self.padding.height * 2)
        // The hairline in the look the app has now (cmux's light or dark).
        if let back = panel.contentView {
            back.effectiveAppearance.performAsCurrentDrawingAppearance { back.layer?.borderColor = NSColor.separatorColor.cgColor }
        }
        panel.orderFront(nil)
    }

    func hide() {
        panel?.orderOut(nil)
    }

    /// Where a tip of `size` goes for a pointer at `pointer`: under it and to its right, as AppKit puts one, moved to
    /// stay on `screen` (the pointer's screen: a pane on a second screen keeps its tips there), and above the pointer
    /// when there is no room under it.
    static func frame(size: NSSize, pointer: NSPoint, screen: NSRect?) -> NSRect {
        var frame = NSRect(x: pointer.x, y: pointer.y - 20 - size.height, width: size.width, height: size.height)
        guard let screen else { return frame }
        if frame.minY < screen.minY { frame.origin.y = pointer.y + 12 }
        frame.origin.y = min(frame.origin.y, screen.maxY - size.height)
        frame.origin.x = max(min(frame.origin.x, screen.maxX - size.width), screen.minX)
        return frame
    }

    private func make() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        // The helper is never the active app: a panel that hides when its app is not would never show.
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.helpWindow)))
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.animationBehavior = .none
        let back = NSVisualEffectView()
        back.material = .toolTip
        back.blendingMode = .behindWindow
        back.state = .active
        back.wantsLayer = true
        back.layer?.cornerRadius = 4
        back.layer?.masksToBounds = true
        back.layer?.borderWidth = 0.5
        label.font = .toolTipsFont(ofSize: 0)
        label.textColor = .labelColor
        label.isSelectable = false
        back.addSubview(label)
        panel.contentView = back
        return panel
    }
}
