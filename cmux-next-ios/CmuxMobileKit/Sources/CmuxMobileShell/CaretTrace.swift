#if DEBUG && os(iOS)
import CmuxMobileModel
import CmuxMobileSupport
import QuartzCore
import UIKit

/// DEV switch `debug.caretTrace` (``DevSwitch/debugCaretTrace``, off by default): while it is on,
/// the focused composer field's caret and the keyboard go to a rolling file in the app's container,
/// `Documents/caret-trace/caret-trace.txt` (then `caret-trace.1.txt`, `caret-trace.2.txt`), for a
/// caret seen on a phone and in no simulator (Aziz, 2026-12-06: Chief's caret about 34 pt up,
/// above the field's top edge). cmux-next-ios/verify/keyboard-pin.md, "Caret trace on a phone".
///
/// A line for each frame on which the caret, the field or the keyboard moved (``geometry(of:)``),
/// with ``KeyboardPinTrace/caretReading(_:in:cursors:)``'s readings, the keyboard's top (`kb=`) and
/// the composer's dock (`dg=`); a line per keyboard notification, per focus change and per change
/// of the app's activity. Every line starts with its time since the trace started (`t=`) and the
/// wall clock (`wall=`, UTC).
///
/// It draws nothing and changes no view, responder or layout: no probe label (the launch
/// argument's ``KeyboardPinTrace`` keeps its own). The display link runs only while a composer field
/// is focused. The switch applies live: flipping it starts or stops the trace with no relaunch.
@MainActor
final class CaretTrace: NSObject {
    /// The folder in Documents, and the files' name before `.txt` / `.<n>.txt`.
    static let fileName = "caret-trace"
    /// About 2 MB a file, three files: the newest 4 to 6 MB of readings.
    static let fileCap = 2 * 1024 * 1024
    static let keptFiles = 3
    static let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(fileName, isDirectory: true)

    /// One writer for every run of the trace in this launch, so two runs never hold the file at once.
    private static let file = RollingTraceFile(directory: directory, name: fileName, cap: fileCap, kept: keptFiles)
    private static var attached = false
    private static var running: CaretTrace?

    /// Whether the switch is on in `defaults`.
    nonisolated static func isOn(_ defaults: UserDefaults = .standard) -> Bool {
        DevSwitch.debugCaretTrace.current(in: defaults) == "on"
    }

    /// Follows the switch from launch on (ShellView): starts the trace when it is on, and starts or
    /// stops it whenever it flips (Settings > Developer > Switches, `cmux-dev://switch`, switch.sh).
    static func attach() {
        guard !attached else { return }
        attached = true
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: .main) { _ in
            MainActor.assumeIsolated { CaretTrace.follow() }
        }
        follow()
    }

    private static func follow() {
        let on = isOn()
        if on, running == nil {
            running = CaretTrace()
        } else if !on, let trace = running {
            trace.stop()
            running = nil
        }
    }

    /// The tokens that decide whether a frame's line is written: the window's size, the field, the
    /// keyboard's top, the dock's top, the drawn caret's top, bottom and x (not its opacity, which
    /// blinks), UIKit's caret rect, the visible text band, the glass, the text view's offset, the
    /// selection and the line count. A frame where none of them moved writes nothing.
    nonisolated static let geometryKeys: Set<String> = ["win", "field", "kb", "dg", "cr", "crm", "vis", "gl", "tvo", "sel", "ln"]

    /// A line's ``geometryKeys`` tokens, in the line's order: two frames with the same geometry are
    /// one line in the file.
    nonisolated static func geometry(of line: String) -> String {
        line.split(separator: " ").compactMap { token -> String? in
            guard let equals = token.firstIndex(of: "="), geometryKeys.contains(String(token[..<equals])) else { return nil }
            if token.hasPrefix("cr=") { return token.split(separator: ",").prefix(3).joined(separator: ",") }
            return String(token)
        }.joined(separator: " ")
    }

    private let start = CACurrentMediaTime()
    private let lines: AsyncStream<String>.Continuation
    private let clock = ISO8601DateFormatter()
    private var link: CADisplayLink?
    private var observers: [NSObjectProtocol] = []
    private weak var focused: UITextView?
    private var lastGeometry: String?
    /// UIKit's cursor views, from the last walk of the window, and when it ran. A walk of the whole
    /// window on every frame would cost the main thread more than the readings while someone types,
    /// so it runs again only when the selection, the text, the field or the keyboard moved, a cursor
    /// left the window or hid, or a quarter second passed. The cursors' own places are read every frame.
    private var cursors: [UIView] = []
    private var cursorsRead: CFTimeInterval = -.infinity
    private var cursorsKey = ""

    private override init() {
        let (stream, lines) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(10_000))
        self.lines = lines
        let file = CaretTrace.file
        // In order and off the main thread: a write never holds a frame.
        Task.detached(priority: .utility) {
            for await line in stream { await file.append(line) }
            await file.close()
        }
        super.init()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        write("ev=start " + Self.about())
        observe()
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        // A composer focused before the switch went on.
        var field: UITextView?
        if let window = KeyboardPinTrace.keyWindow, let found = KeyboardPinTrace.composerField(in: window) as? UITextView,
           found.isFirstResponder {
            field = found
        }
        focus(field)
    }

    private func stop() {
        write("ev=stop")
        link?.invalidate()
        link = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        lines.finish()
    }

    private func write(_ text: String, at time: CFTimeInterval = CACurrentMediaTime()) {
        lines.yield(String(format: "t=%.4f wall=%@ ", time - start, clock.string(from: Date())) + text)
    }

    /// The build and the device, for the start line.
    private static func about() -> String {
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: system.machine) { bytes in String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "-"
        let build = info["CFBundleVersion"] as? String ?? "-"
        return "file=\(fileName) model=\(model) ios=\(UIDevice.current.systemVersion) app=\(version)/\(build) bundle=\(Bundle.main.bundleIdentifier ?? "-")"
    }

    private static func isComposer(_ view: UIView) -> Bool {
        guard let id = view.accessibilityIdentifier else { return false }
        return KeyboardPinTrace.fieldIDs.contains(id)
    }

    private func observe() {
        let center = NotificationCenter.default
        for (name, label) in KeyboardPinTrace.keyboardNotifications {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let event = KeyboardPinTrace.KeyboardEvent(note.userInfo ?? [:])
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let window = self.focused?.window ?? KeyboardPinTrace.keyWindow
                    self.write(KeyboardPinTrace.keyboardLine(label, event, inherited: UIView.inheritedAnimationDuration, window: window))
                }
            })
        }
        observers.append(center.addObserver(forName: UITextView.textDidBeginEditingNotification, object: nil, queue: .main) { [weak self] note in
            let text = note.object as? UITextView
            MainActor.assumeIsolated {
                guard let self, let text, Self.isComposer(text) else { return }
                self.focus(text)
            }
        })
        observers.append(center.addObserver(forName: UITextView.textDidEndEditingNotification, object: nil, queue: .main) { [weak self] note in
            let text = note.object as? UITextView
            MainActor.assumeIsolated {
                guard let self, let text, text === self.focused else { return }
                self.focus(nil)
            }
        })
        for (name, label) in [(UIApplication.didBecomeActiveNotification, "active"), (UIApplication.willResignActiveNotification, "inactive")] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.write("ev=\(label)") }
            })
        }
    }

    /// Follows `field` (nil: none), with a line for the change; the display link runs only while one is focused.
    private func focus(_ field: UITextView?) {
        if field === focused, field != nil { return }
        if let old = focused { write("ev=blur field=\(old.accessibilityIdentifier ?? "?")") }
        focused = field
        lastGeometry = nil
        cursors = []
        cursorsRead = -.infinity
        if let field { write("ev=focus field=\(field.accessibilityIdentifier ?? "?")") }
        link?.isPaused = field == nil
    }

    @objc private func tick(_: CADisplayLink) {
        guard let field = focused, field.isFirstResponder, let window = field.window else {
            focus(nil)
            return
        }
        var parts = [String(format: "win=%.0fx%.0f", window.bounds.width, window.bounds.height),
                     "field=\(field.accessibilityIdentifier ?? "?")"]
        let rect = MobileKeyboardProbe().onScreen(field, in: window)
        parts.append(String(format: "fy=%.2f fb=%.2f", rect.minY, rect.maxY))
        if let keyboard = KeyboardPinTrace.keyboardRect(in: window) {
            parts.append(String(format: "kb=%.2f", keyboard.minY))
        } else {
            parts.append("kb=-")
        }
        if let dock = KeyboardPinTrace.dockGuide(above: field) {
            let frame = dock.owningView.map { window.convert(dock.layoutFrame, from: $0) } ?? .zero
            parts.append(String(format: "dg=%.2f", frame.minY))
        } else {
            parts.append("dg=-")
        }
        let selection = field.selectedRange
        let key = parts.joined(separator: " ") + String(format: " %d,%d %.2f %d", selection.location, selection.length,
                                                       field.contentOffset.y, (field.text as NSString?)?.length ?? 0)
        // Now, not the link's target time: the first frame after the link resumes reports a target
        // from before it paused (a reading timed before the focus line that resumed it).
        let now = CACurrentMediaTime()
        if key != cursorsKey || now - cursorsRead > 0.25 || cursors.contains(where: { $0.window !== window || $0.isHidden }) {
            cursors = KeyboardPinTrace.cursorViews(in: window)
            cursorsRead = now
            cursorsKey = key
        }
        parts.append(KeyboardPinTrace.caretReading(field, in: window, cursors: cursors))
        let line = parts.joined(separator: " ")
        let geometry = Self.geometry(of: line)
        guard geometry != lastGeometry else { return }
        lastGeometry = geometry
        write(line, at: now)
    }
}
#endif
