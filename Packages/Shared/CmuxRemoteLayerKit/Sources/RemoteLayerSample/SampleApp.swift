import AppKit
import CmuxRemoteLayerKit
import SwiftUI

// The sample any-content pane: every kind of input a pane forwards lands on a control here and is listed in the event
// log, so a screenshot shows what arrived. It also misbehaves on request, for the pane's crash and hang states:
//   --start-delay SECONDS   wait before connecting (the pane's loading state)
//   --resize-markers        draw a magenta edge, a green top bar and a yellow bottom-right corner over the view, so a
//                           recording of a resize shows frame by frame whether the picture fits the pane (with cmux's
//                           `debug.remote_layer {op: "ring"}`)
//   --draw-delay MS         take MS milliseconds more to lay out each new size, as a heavy app does (how a slow helper
//                           paces a live resize, and how cmux stops waiting for one that falls too far behind)
//   Crash / Hang / Quit     end the process with a signal / block its main thread / exit cleanly

@main
enum SampleMain {
    /// The process's entry: main-actor code from the start, as an AppKit app's is.
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        func argument(_ name: String) -> String? {
            arguments.firstIndex(of: name).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        _ = RemoteLayerApplication.shared  // the SDK's application, before any view (SwiftUI keeps the app it finds)
        if let delay = argument("--start-delay").flatMap(Double.init) { Thread.sleep(forTimeInterval: delay) }
        let view = SampleView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let helper = RemoteLayerHelper(name: "Sample Helper", view: view)
        helper.onTheme = { view.apply($0) }
        helper.onFocus = { view.log($0 ? "focus: pane has the keyboard" : "focus: keyboard left the pane") }
        if arguments.contains("--resize-markers") { view.showResizeMarkers() }
        let drawDelay = argument("--draw-delay").flatMap(Double.init) ?? 0
        // One line per resize, once it settles: a line per frame of a live resize would scroll the log under the person.
        helper.onResize = { size in
            view.resized(to: size)
            if drawDelay > 0 { Thread.sleep(forTimeInterval: drawDelay / 1000) }
        }
        // The view is in AppKit's live resize while cmux resizes the pane (inLiveResize reads true).
        helper.onLiveResize = { started in
            if started { view.log("live resize: started (inLiveResize \(view.inLiveResize))") }
        }
        helper.onConnection = { view.log($0 ? "connected to cmux" : "pane closed") }
        helper.onTooltip = { view.log($0.map { "tooltip: shown \"\($0)\"" } ?? "tooltip: hidden") }
        view.onTitle = { helper.setTitle($0) }
        view.onContent = { helper.contentDidChange() }
        helper.run()
    }
}

@MainActor
final class SampleView: NSView, NSTextFieldDelegate {
    /// The tab's title: the text field's, when the person presses Return in it (empty: the helper's name). Never on a
    /// press of another control: the tab strip rolls a tab's title each time it changes.
    var onTitle: ((String) -> Void)?
    /// The log changed (a new line), so cmux's copy of the helper's accessibility tree shows it.
    var onContent: (() -> Void)?
    private let header = NSTextField(labelWithString: "Sample Helper")
    private let subtitle = NSTextField(labelWithString: "A separate process, drawn in this pane")
    private let field = NSTextField(string: "")
    private let button = NSButton(title: "Press Me", target: nil, action: nil)
    private let checkbox = NSButton(checkboxWithTitle: "Checkbox", target: nil, action: nil)
    private let slider = NSSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let canvas = GestureCanvas()
    private let dropZone = DropZone()
    private let hoverZone = HoverZone()
    /// A tooltip, a popover, an alert and a sheet in AppKit, and the same from SwiftUI.
    private let overlays = OverlayRow()
    private lazy var swiftUIOverlays: NSHostingView<SwiftUIOverlays> = {
        let view = NSHostingView(rootView: SwiftUIOverlays(log: { [weak self] in self?.log($0) }))
        view.sizingOptions = []
        return view
    }()
    private let crash = NSButton(title: "Crash Helper", target: nil, action: nil)
    private let hang = NSButton(title: "Hang Helper", target: nil, action: nil)
    private let quit = NSButton(title: "Quit Helper", target: nil, action: nil)
    private let statesLabel = NSTextField(labelWithString: "Test pane states:")
    private let logView = NSTextView()
    private let logScroll = NSScrollView()
    private let textScroll = NSScrollView()
    private let textView = NSTextView()
    private var presses = 0
    private var lines: [String] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        header.font = .systemFont(ofSize: 20, weight: .semibold)
        subtitle.textColor = .secondaryLabelColor
        field.placeholderString = "Type here (IME works)"
        field.delegate = self
        field.target = self
        field.action = #selector(named)
        field.setAccessibilityLabel("Sample text field")
        button.bezelStyle = .push
        button.target = self
        button.action = #selector(pressed)
        checkbox.target = self
        checkbox.action = #selector(toggled)
        slider.target = self
        slider.action = #selector(slid)
        slider.setAccessibilityLabel("Sample slider")
        popup.addItems(withTitles: ["Alpha", "Beta", "Gamma"])
        popup.target = self
        popup.action = #selector(picked)
        crash.target = self
        crash.action = #selector(crashNow)
        crash.contentTintColor = .systemRed
        hang.target = self
        hang.action = #selector(hangNow)
        quit.target = self
        quit.action = #selector(quitNow)
        statesLabel.textColor = .secondaryLabelColor
        canvas.log = { [weak self] in self?.log($0) }
        dropZone.log = { [weak self] in self?.log($0) }
        hoverZone.log = { [weak self] in self?.log($0) }
        overlays.log = { [weak self] in self?.log($0) }
        textView.isRichText = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.string = (1...60).map { "Line \($0): scroll me with the trackpad or a wheel" }.joined(separator: "\n")
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textScroll.documentView = textView
        textScroll.hasVerticalScroller = true
        textScroll.borderType = .lineBorder
        logView.isEditable = false
        logView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logView.isVerticallyResizable = true
        logView.autoresizingMask = [.width]
        logView.setAccessibilityLabel("Event log")
        logScroll.documentView = logView
        logScroll.hasVerticalScroller = true
        logScroll.borderType = .lineBorder
        for view in [header, subtitle, field, button, checkbox, slider, popup, overlays, swiftUIOverlays, canvas, dropZone, hoverZone, textScroll, logScroll, statesLabel, crash, hang, quit] as [NSView] {
            addSubview(view)
        }
        log("sample helper pid \(getpid())")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    private var resizeSteps = 0

    /// Logs a resize 0.3 seconds after the last one of a burst, with how many steps it took.
    func resized(to size: NSSize) {
        resizeSteps += 1
        let steps = resizeSteps
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, resizeSteps == steps else { return }  // a later resize came: it logs
            log("resize: \(Int(size.width))x\(Int(size.height)) @\(window?.backingScaleFactor ?? 0)x (\(steps) step\(steps == 1 ? "" : "s"))")
            resizeSteps = 0
        }
    }

    func showResizeMarkers() {
        let markers = ResizeMarkers(frame: bounds)
        markers.autoresizingMask = [.width, .height]
        addSubview(markers)
    }

    /// A plain layout by hand: two columns over the log, with Crash, Hang and Quit alone in a row at the bottom, so every
    /// control stays inside the pane from about 360 x 420 up (a pane split in two included). Those three end the helper:
    /// they sat 8 points under the slider once, and a slider drag that started a little low crashed it (2026-12-10).
    override func layout() {
        super.layout()
        let w = bounds.width, pad: CGFloat = 16
        let column = (w - pad * 3) / 2
        let right = pad * 2 + column
        header.frame = NSRect(x: pad, y: 12, width: w - pad * 2, height: 26)
        subtitle.frame = NSRect(x: pad, y: 38, width: w - pad * 2, height: 18)
        field.frame = NSRect(x: pad, y: 64, width: column, height: 24)
        let buttonWidth = min(120, column * 0.55)
        button.frame = NSRect(x: right, y: 61, width: buttonWidth, height: 30)
        // As wide as its box and title: AppKit toggles a checkbox on those, not on the rest of its frame.
        checkbox.frame = NSRect(x: right + buttonWidth + 8, y: 64, width: min(checkbox.fittingSize.width, max(column - buttonWidth - 8, 40)), height: 24)
        slider.frame = NSRect(x: pad, y: 98, width: column, height: 24)
        popup.frame = NSRect(x: right, y: 96, width: min(120, column), height: 28)
        overlays.frame = NSRect(x: pad, y: 132, width: w - pad * 2, height: 28)
        swiftUIOverlays.frame = NSRect(x: pad, y: 166, width: w - pad * 2, height: 26)
        let top: CGFloat = 200
        let statesRow: CGFloat = 28, statesGap: CGFloat = 16
        let row = max((bounds.height - top - statesRow - statesGap) * 0.42, 60)
        canvas.frame = NSRect(x: pad, y: top, width: column, height: row)
        let half = (row - 8) / 2
        dropZone.frame = NSRect(x: right, y: top, width: column, height: half)
        hoverZone.frame = NSRect(x: right, y: top + 8 + half, width: column, height: half)
        let lower = top + 8 + row
        let rest = max(bounds.height - lower - pad - statesRow - statesGap, 60)
        textScroll.frame = NSRect(x: pad, y: lower, width: column, height: rest)
        logScroll.frame = NSRect(x: right, y: lower, width: column, height: rest)
        // Crash, Hang and Quit: a labeled row of their own at the bottom, far from the slider and the other controls.
        let states = lower + rest + statesGap
        // The label only where the three buttons keep room for their titles.
        statesLabel.isHidden = w < 560
        let labelWidth = statesLabel.isHidden ? 0 : statesLabel.fittingSize.width
        statesLabel.frame = NSRect(x: pad, y: states + 5, width: labelWidth, height: 18)
        let first = pad + (statesLabel.isHidden ? 0 : labelWidth + 8)
        let third = (w - first - pad - 16) / 3
        crash.frame = NSRect(x: first, y: states, width: third, height: statesRow)
        hang.frame = NSRect(x: first + third + 8, y: states, width: third, height: statesRow)
        quit.frame = NSRect(x: first + (third + 8) * 2, y: states, width: third, height: statesRow)
    }

    func apply(_ theme: RemoteLayerHelper.Theme) {
        layer?.backgroundColor = theme.background.cgColor
        header.textColor = theme.foreground
        canvas.accent = theme.accentColor
        log("theme: \(theme.isDark ? "dark" : "light")")
    }

    func log(_ line: String) {
        let stamp = String(format: "%.3f", ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 1000))
        lines.append("\(stamp) \(line)")
        if lines.count > 300 { lines.removeFirst(lines.count - 300) }
        unshownLines += 1
        // Shown once per turn of the main run loop, however many lines came in it (a slider drag logs every value):
        // the log is redrawn once a frame at most, not once a line.
        logTurn.schedule()
    }

    private var unshownLines = 0
    private lazy var logTurn = OncePerTurn { [weak self] in self?.showLog() }

    /// Appends the lines logged since the last time to the text view and drops the oldest past 300, instead of setting
    /// its whole text: laying out 300 lines on every slider value took most of a frame.
    private func showLog() {
        guard unshownLines > 0, let storage = logView.textStorage else { return }
        let fresh = lines.suffix(min(unshownLines, lines.count))
        unshownLines = 0
        let attributes: [NSAttributedString.Key: Any] = [.font: logView.font ?? .monospacedSystemFont(ofSize: 11, weight: .regular),
                                                          .foregroundColor: NSColor.textColor]
        storage.beginEditing()
        storage.append(NSAttributedString(string: (storage.length == 0 ? "" : "\n") + fresh.joined(separator: "\n"), attributes: attributes))
        let text = storage.string as NSString
        var drop = 0
        var count = 0
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: [.byLines, .substringNotRequired, .reverse]) { _, _, enclosing, stop in
            count += 1
            if count > 300 { drop = NSMaxRange(enclosing); stop.pointee = true }
        }
        if drop > 0 { storage.deleteCharacters(in: NSRange(location: 0, length: drop)) }
        storage.endEditing()
        logView.scrollToEndOfDocument(nil)
        onContent?()
    }

    @objc private func pressed() {
        presses += 1
        button.title = "Pressed \(presses)"
        log("button: pressed (\(presses))")
    }

    @objc private func named() {
        log("title: \(field.stringValue)")
        onTitle?(field.stringValue)
    }

    @objc private func toggled() { log("checkbox: \(checkbox.state == .on ? "on" : "off")") }
    @objc private func slid() { log(String(format: "slider: %.2f", slider.doubleValue)) }
    @objc private func picked() { log("popup: \(popup.titleOfSelectedItem ?? "")") }

    @objc private func crashNow() {
        log("crash: raising SIGSEGV")
        // A real crash, as a buggy helper would have: cmux must show the error state and keep running.
        raise(SIGSEGV)
    }

    @objc private func quitNow() {
        log("quit: exit status 0")
        // A clean quit: the pane says the helper quit, not that it crashed.
        exit(0)
    }

    @objc private func hangNow() {
        log("hang: main thread blocked")
        // Never returns: cmux sees its input go unacknowledged and shows the not-responding state.
        while true { sleep(1) }
    }

    func controlTextDidChange(_ notification: Notification) { log("text: \(field.stringValue)") }

    @objc func copy(_ sender: Any?) { log("edit: copy") }
}

/// Logs every pointer and trackpad event it gets, and draws the last pinch and rotation.
/// Runs `body` once at the end of the main run loop's current turn, however often ``schedule()`` is called in it.
@MainActor
final class OncePerTurn {
    private let body: @MainActor () -> Void
    private var queued = false

    init(_ body: @escaping @MainActor () -> Void) {
        self.body = body
    }

    func schedule() {
        guard !queued else { return }
        queued = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            // main-proof: blocks performed on RunLoop.main run on the main thread
            MainActor.assumeIsolated {
                guard let self else { return }
                self.queued = false
                self.body()
            }
        }
    }
}

final class GestureCanvas: NSView, NSMenuDelegate {
    var log: ((String) -> Void)?
    var accent: NSColor = .controlAccentColor { didSet { needsDisplay = true } }
    private var scale: CGFloat = 1
    private var angle: CGFloat = 0
    private var dot: NSPoint?
    private var pressure: Float = 0

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Gesture canvas" }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let side = min(bounds.width, bounds.height) * 0.35 * scale
        let transform = NSAffineTransform()
        transform.translateX(by: center.x, yBy: center.y)
        transform.rotate(byDegrees: angle)
        let square = NSBezierPath(rect: NSRect(x: -side / 2, y: -side / 2, width: side, height: side))
        square.transform(using: transform as AffineTransform)
        accent.withAlphaComponent(0.4 + CGFloat(pressure) * 0.6).setFill()
        square.fill()
        if let dot {
            NSColor.systemPink.setFill()
            NSBezierPath(ovalIn: NSRect(x: dot.x - 5, y: dot.y - 5, width: 10, height: 10)).fill()
        }
        ("Gestures: click, drag, pinch, rotate, swipe, force click" as NSString)
            .draw(at: NSPoint(x: 8, y: 6), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
    }

    private func point(_ event: NSEvent) -> NSPoint { convert(event.locationInWindow, from: nil) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let at = point(event)
        dot = at
        log?("mouse: down \(Int(at.x)),\(Int(at.y)) clicks \(event.clickCount)")
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let at = point(event)
        dot = at
        log?("mouse: drag \(Int(at.x)),\(Int(at.y))")
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) { log?("mouse: up") }
    override func rightMouseDown(with event: NSEvent) { log?("mouse: right down") ; super.rightMouseDown(with: event) }
    override func otherMouseDown(with event: NSEvent) { log?("mouse: other down (button \(event.buttonNumber))") }

    override func magnify(with event: NSEvent) {
        scale = min(max(scale * (1 + event.magnification), 0.3), 2.5)
        log?(String(format: "pinch: %+.2f -> %.2fx", event.magnification, scale))
        needsDisplay = true
    }

    override func rotate(with event: NSEvent) {
        angle += CGFloat(event.rotation)
        log?(String(format: "rotate: %+.1f deg", event.rotation))
        needsDisplay = true
    }

    override func swipe(with event: NSEvent) {
        log?("swipe: \(event.deltaX > 0 ? "left" : event.deltaX < 0 ? "right" : event.deltaY > 0 ? "up" : "down")")
    }

    override func smartMagnify(with event: NSEvent) {
        scale = scale > 1 ? 1 : 2
        log?("smart magnify: \(scale)x")
        needsDisplay = true
    }

    override func pressureChange(with event: NSEvent) {
        pressure = event.pressure
        log?(String(format: "force touch: stage %d pressure %.2f", event.stage, event.pressure))
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        log?("key: down \(event.keyCode) \"\(event.characters ?? "")\" mods \(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)")
    }

    override func keyUp(with event: NSEvent) { log?("key: up \(event.keyCode)") }

    override func scrollWheel(with event: NSEvent) {
        log?(String(format: "scroll: %.1f,%.1f precise %@ phase %lu", event.scrollingDeltaX, event.scrollingDeltaY,
                    event.hasPreciseScrollingDeltas ? "yes" : "no", event.phase.rawValue))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu(title: "Canvas")
        menu.addItem(withTitle: "Reset", action: #selector(reset), keyEquivalent: "").target = self
        menu.delegate = self
        return menu
    }

    func menuWillOpen(_ menu: NSMenu) { log?("menu: opened") }
    func menuDidClose(_ menu: NSMenu) { log?("menu: closed") }

    @objc private func reset() {
        scale = 1
        angle = 0
        log?("menu: reset")
        needsDisplay = true
    }
}

/// Takes dropped text, files and images.
final class DropZone: NSView {
    var log: ((String) -> Void)?
    private var over = false { didSet { needsDisplay = true } }
    private var last = "Drop text or files here"

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.string, .fileURL, .URL, .png, .tiff])
        setAccessibilityElement(true)
        setAccessibilityLabel("Drop zone")
        setAccessibilityRole(.group)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        (over ? NSColor.controlAccentColor.withAlphaComponent(0.25) : NSColor.quaternaryLabelColor).setFill()
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        path.fill()
        NSColor.secondaryLabelColor.setStroke()
        path.setLineDash([4, 3], count: 2, phase: 0)
        path.stroke()
        (last as NSString).draw(in: bounds.insetBy(dx: 10, dy: 8), withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor])
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        over = true
        log?("drag: entered (\(sender.draggingPasteboard.types?.map(\.rawValue).joined(separator: ", ") ?? ""))")
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { .copy }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        over = false
        log?("drag: exited")
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        over = false
        let board = sender.draggingPasteboard
        if let urls = board.readObjects(forClasses: [NSURL.self]) as? [URL], let url = urls.first {
            last = "Dropped: \(url.isFileURL ? url.lastPathComponent : url.absoluteString)"
        } else if let text = board.string(forType: .string) {
            last = "Dropped: \(text)"
        } else if board.data(forType: .png) != nil || board.data(forType: .tiff) != nil {
            last = "Dropped: an image"
        }
        log?("drop: \(last)")
        needsDisplay = true
        return true
    }
}

/// Lights up under the pointer and shows the pointing hand: hover and cursor forwarding.
final class HoverZone: NSView {
    var log: ((String) -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Hover zone" }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func draw(_ dirtyRect: NSRect) {
        (hovering ? NSColor.systemGreen.withAlphaComponent(0.35) : NSColor.quaternaryLabelColor).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        ((hovering ? "Hovering (pointing hand)" : "Hover here") as NSString)
            .draw(in: bounds.insetBy(dx: 10, dy: 8), withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor])
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        log?("hover: entered")
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        log?("hover: exited")
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.pointingHand.set()
    }
}

/// The `--resize-markers` overlay: a magenta edge on the view's bounds, a green bar along its top and a yellow square
/// at its bottom right. It takes no clicks.
final class ResizeMarkers: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0, green: 0.85, blue: 0, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 30).fill()
        NSColor(srgbRed: 1, green: 0.9, blue: 0, alpha: 1).setFill()
        NSRect(x: bounds.width - 40, y: bounds.height - 40, width: 40, height: 40).fill()
        NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1).setStroke()
        let edge = NSBezierPath(rect: bounds.insetBy(dx: 3, dy: 3))
        edge.lineWidth = 6
        edge.stroke()
    }
}
