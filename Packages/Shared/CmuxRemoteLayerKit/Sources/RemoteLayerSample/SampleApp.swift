import AppKit
import CmuxRemoteLayerKit

// The sample any-content pane: every kind of input a pane forwards lands on a control here and is listed in the event
// log, so a screenshot shows what arrived. It also misbehaves on request, for the pane's crash and hang states:
//   --start-delay SECONDS   wait before connecting (the pane's loading state)
//   --resize-markers        draw a magenta edge, a green top bar and a yellow bottom-right corner over the view, so a
//                           recording of a resize shows frame by frame whether the picture fits the pane (with cmux's
//                           `debug.remote_layer {op: "ring"}`)
//   --draw-delay MS         take MS milliseconds more to lay out each new size, as a heavy app does (how a slow helper
//                           paces a live resize, and how cmux stops waiting for one that falls too far behind)
//   --glass                 Liquid Glass over the helper's own content and over the pane's background, instead of the
//                           input sample (SampleGlass.swift); with --opaque-canvas, over the old opaque canvas
//   Crash / Hang / Quit     end the process with a signal / block its main thread / exit cleanly
// It is a v2 helper: one process serves every pane opened on it (Open Another Pane asks cmux for one more), declares
// CMUXHelperBackground in its embedded Info.plist (Info.plist beside Package.swift), and logs its lifecycle to
// ~/Library/Logs/cmux-helper-sample/<pid>.log (SampleLifecycleLog.swift).
// Opened with --cmux-sidebar (as cmux opens the left sidebar's surface) it draws the sidebar sample in that surface
// instead (SidebarSample.swift). SampleArguments.swift reads the command line and an open's own arguments.

@main
enum SampleMain {
    /// The process's entry: main-actor code from the start, as an AppKit app's is.
    @MainActor
    static func main() {
        if let delay = SampleArguments(CommandLine.arguments).startDelay { Thread.sleep(forTimeInterval: delay) }
        var panes = 0
        weak var running: RemoteLayerHelper?
        let access = SampleAccessFollowers()
        let helper = RemoteLayerHelper(name: "Sample Helper") { open, cmux in
            access.follow(cmux)
            // Only what this open asks for: a process a sidebar started has the sidebar's flags on its command line, and
            // a tab opened on it later is a pane.
            let own = SampleArguments(open.args)
            if own.sidebar { return SidebarSample.surface(options: own, cmux: cmux, access: access) }
            panes += 1
            // An open's own arguments; the process's only for its first pane (the one it was launched for): one
            // process serves every pane, so a flag the first open launched it with must not reach a later one.
            let launched = panes == 1 ? CommandLine.arguments : []
            func has(_ flag: String) -> Bool { open.args.contains(flag) || launched.contains(flag) }
            if has("--glass"), let glass = SampleGlass.surface(opaqueCanvas: has("--opaque-canvas")) { return glass }
            let view = SampleView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
            view.showPane(open.id, number: panes)
            view.onOpenAnother = { running?.requestSurface(args: ["--from", open.id]) }
            let surface = RemoteLayerSurface(view: view)
            surface.onTheme = { view.apply($0) }
            surface.onFocus = { view.log($0 ? "focus: pane has the keyboard" : "focus: keyboard left the pane") }
            if own.resizeMarkers { view.showResizeMarkers() }
            let delay = own.drawDelay
            surface.onResize = { size in
                view.resized(to: size)
                if delay > 0 { Thread.sleep(forTimeInterval: delay / 1000) }
            }
            surface.onLiveResize = { started in
                if started { view.log("live resize: started (inLiveResize \(view.inLiveResize))") }
            }
            view.log("connected to cmux")
            view.cmuxRow.follow(cmux)
            access.add { [weak view] in
                view?.cmuxRow.accessChanged()
                return view != nil
            }
            view.cmuxRow.connectionChanged()
            view.attentionRow.follow(surface)
            view.onTitle = { [weak surface] in surface?.setTitle($0) }
            view.onContent = { [weak surface] in surface?.contentDidChange() }
            return surface
        }
        running = helper
        let lifecycle = SampleLifecycleLog()
        lifecycle.follow(helper)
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
    /// Asks cmux for one more pane on this same process.
    var onOpenAnother: (() -> Void)?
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
    /// The access to cmux this helper has, and a button that uses it (SampleCmuxRow.swift).
    let cmuxRow = SampleCmuxRow()
    /// Notify, Badge +1 and Clear Badge (SampleAttentionRow.swift).
    let attentionRow = SampleAttentionRow()
    private let crash = NSButton(title: "Crash Helper", target: nil, action: nil)
    private let hang = NSButton(title: "Hang Helper", target: nil, action: nil)
    private let quit = NSButton(title: "Quit Helper", target: nil, action: nil)
    private let another = NSButton(title: "Open Another Pane", target: nil, action: nil)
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
        another.bezelStyle = .push
        another.target = self
        another.action = #selector(openAnother)
        statesLabel.textColor = .secondaryLabelColor
        canvas.log = { [weak self] in self?.log($0) }
        dropZone.log = { [weak self] in self?.log($0) }
        hoverZone.log = { [weak self] in self?.log($0) }
        cmuxRow.log = { [weak self] in self?.log($0) }
        attentionRow.log = { [weak self] in self?.log($0) }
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
        for view in [header, subtitle, field, button, checkbox, slider, popup, cmuxRow, attentionRow, canvas, dropZone, hoverZone, textScroll, logScroll, statesLabel, crash, hang, quit, another] as [NSView] {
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
    /// control stays inside the pane from about 360 x 360 up (a pane split in two included). Those three end the helper:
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
        let anotherWidth = min(another.fittingSize.width, max(column - min(120, column) - 8, 40))
        another.frame = NSRect(x: w - pad - anotherWidth, y: 96, width: anotherWidth, height: 28)
        cmuxRow.frame = NSRect(x: pad, y: 130, width: w - pad * 2, height: 26)
        attentionRow.frame = NSRect(x: pad, y: 162, width: w - pad * 2, height: 26)
        let top: CGFloat = 196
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

    /// Which pane of this process this view is: every pane shows the same pid, each its own id.
    func showPane(_ id: String, number: Int) {
        subtitle.stringValue = "Pane \(number) (\(id)) of process \(getpid()), drawn in this pane"
        log("pane \(number): surface \(id)")
    }

    @objc private func openAnother() {
        log("open another pane: asked cmux")
        onOpenAnother?()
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
        SampleMisbehavior().crash()
    }

    @objc private func quitNow() {
        log("quit: exit status 0")
        SampleMisbehavior().quit()
    }

    @objc private func hangNow() {
        log("hang: main thread blocked")
        SampleMisbehavior().hang()
    }

    func controlTextDidChange(_ notification: Notification) { log("text: \(field.stringValue)") }

    @objc func copy(_ sender: Any?) { log("edit: copy") }
}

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

/// Tells every pane of the process that its access to cmux changed: `cmux.onAccess` is one callback, and one process
/// serves every pane.
@MainActor
final class SampleAccessFollowers {
    private var followers: [@MainActor () -> Bool] = []
    private var following = false

    func follow(_ cmux: RemoteLayerCmux) {
        guard !following else { return }
        following = true
        cmux.onAccess = { [weak self] _ in self?.changed() }
    }

    /// Runs `changed` at each change until it returns false (its pane is gone).
    func add(_ changed: @escaping @MainActor () -> Bool) { followers.append(changed) }

    func changed() { followers = followers.filter { $0() } }
}
