// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// The iPhone Use `mirroring` driver's hands and eyes, served by the Computer Use worker so the
/// iPhone Mirroring window is captured and driven under the grants the person already gave cmux
/// Remote (Screen Recording, Accessibility): no second prompt. The app sends control lines of type
/// `iphone-mirroring` (`remote-host-call computer_use.iphone_mirroring`); the app maps device points
/// to window points (CmuxNextPhone `MirroringGeometry`), this side only finds, captures and posts.
///
/// Nothing here activates iPhone Mirroring or moves the person's pointer: mouse and key events go
/// to its process (`CGEventPostToPid`) from a private event source, and its Home / App Switcher /
/// Spotlight commands are pressed as menu items through accessibility. Ops:
///
/// - `window`: the app's pid, its main window (number, frame in global points, on screen), whether a
///   phone is connected (no "Connect" prompt in the window) and the prompt's text when not.
/// - `window {content: true}` adds the phone screen's rectangle inside the window (the window's opaque
///   pixels in a capture, window points).
/// - `screenshot {path, crop}`: a PNG of the window (`crop`: of the phone's screen only), with that rectangle.
/// - `perform {steps}`: mouse steps at window points, waits, keys, menu shortcuts, scrolls.
/// - `launch {wait_ms}`: starts the app hidden and in the background when it is not running, never
///   fronting it, and answers with its window (as `window`) once one shows and its prompt has settled
///   (``MirroringLaunch``).
///
/// `window` and `screenshot` answer `prompt_kind` (``MirroringPrompt``); `perform` refuses a window that
/// shows no phone (`mirroring_in_use`: the phone is unlocked and in use; `mirroring_not_connected`).
struct IPhoneMirroring: Sendable {
    static let bundleID = "com.apple.ScreenContinuity"
    /// The main window's accessibility identifier (iPhone Mirroring 2.0, macOS 27).
    static let mainWindowIdentifier = "iphone-mirroring-main"

    enum Failure: Error, CustomStringConvertible, Equatable {
        case notRunning
        case noWindow
        /// The person is using the phone (it is unlocked): iPhone Mirroring paused until it is locked.
        case inUse
        /// The window shows a prompt (connect, unlock, connecting), not the phone's screen.
        case notConnected
        case permission(String)
        case badRequest(String)
        case failed(String)

        var code: String {
            switch self {
            case .notRunning: "mirroring_not_running"
            case .noWindow: "mirroring_no_window"
            case .inUse: "mirroring_in_use"
            case .notConnected: "mirroring_not_connected"
            case .permission: "permission"
            case .badRequest: "bad_request"
            case .failed: "failed"
            }
        }

        var description: String {
            switch self {
            case .notRunning: "iPhone Mirroring is not running"
            case .noWindow: "iPhone Mirroring has no window"
            case .inUse: "iPhone Mirroring paused because the iPhone is unlocked and in use; lock it to mirror it"
            case .notConnected: "iPhone Mirroring shows no phone (it is connecting or waiting for the person)"
            case .permission(let what): "\(what) permission is not granted to the cmux Helper"
            case .badRequest(let why): why
            case .failed(let why): why
            }
        }
    }

    /// One request line's answer fields.
    func handle(_ request: [String: Any]) -> Result<[String: Any], Failure> {
        switch request["op"] as? String {
        case "window":
            guard request["content"] as? Bool == true else { return window().map(\.fields) }
            return measure()
        case "screenshot":
            guard let path = request["path"] as? String, path.hasPrefix("/") else {
                return .failure(.badRequest("screenshot needs an absolute path"))
            }
            return screenshot(to: URL(fileURLWithPath: path), crop: request["crop"] as? Bool ?? false)
        case "perform":
            guard let raw = request["steps"] as? [[String: Any]] else { return .failure(.badRequest("perform needs steps")) }
            let steps = raw.compactMap(MirroringEventStep.init(fields:))
            guard steps.count == raw.count else { return .failure(.badRequest("perform has a step this worker cannot read")) }
            return perform(steps)
        case "launch":
            let wait = (request["wait_ms"] as? NSNumber)?.doubleValue ?? MirroringLaunch.defaultWaitMilliseconds
            return MirroringLaunch.live.run(timeout: min(max(wait, 0), MirroringLaunch.maxWaitMilliseconds) / 1000)
        case let op: return .failure(.badRequest("unknown iphone-mirroring op \(op ?? "nil")"))
        }
    }

    // MARK: Window

    struct WindowState: Sendable, Equatable {
        var pid: pid_t
        var window: CGWindowID
        /// Global points, top-left origin.
        var frame: CGRect
        var onScreen: Bool
        /// A phone's screen shows (no connect, unlock or "in use" prompt in the window).
        var connected: Bool
        /// The prompt's text when not connected ("Unlock Your iPhone ...").
        var prompt: [String]
        /// What the prompt asks of the person (``MirroringPrompt/none`` when the phone shows).
        var promptKind: MirroringPrompt = .none

        var fields: [String: Any] {
            [
                "pid": Int(pid), "window": Int(window), "on_screen": onScreen, "connected": connected, "prompt": prompt,
                "prompt_kind": promptKind.rawValue,
                "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height],
            ]
        }
    }

    static func runningApp() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
    }

    func window() -> Result<WindowState, Failure> {
        guard let app = Self.runningApp() else { return .failure(.notRunning) }
        let pid = app.processIdentifier
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let ax = Self.axMainWindow(pid: pid)
        // The window whose frame is the accessibility main window's; else the largest normal one.
        let candidates = list.compactMap { info -> (CGWindowID, CGRect, Bool)? in
            guard (info[kCGWindowOwnerPID as String] as? Int32) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let number = info[kCGWindowNumber as String] as? UInt32,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.width > 50, frame.height > 50 else { return nil }
            return (number, frame, info[kCGWindowIsOnscreen as String] as? Bool ?? false)
        }
        let chosen = candidates.first { candidate in ax.map { Self.close(candidate.1, $0.frame) } ?? false }
            ?? candidates.filter { $0.1.height > $0.1.width }.max { $0.1.width * $0.1.height < $1.1.width * $1.1.height }
        guard let (number, frame, onScreen) = chosen else { return .failure(.noWindow) }
        let prompt = ax?.texts ?? []
        let kind = ax.map { MirroringPrompt.of(texts: $0.texts, hasButton: $0.hasButton) } ?? .unknown
        return .success(WindowState(pid: pid, window: number, frame: frame, onScreen: onScreen,
                                    connected: kind == .none, prompt: prompt, promptKind: kind))
    }

    private static func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2 && abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
    }

    private struct AXWindow {
        var frame: CGRect
        var texts: [String]
        var hasButton: Bool
    }

    /// The main window through accessibility: its frame, and the text and buttons of a prompt in it.
    private static func axMainWindow(pid: pid_t) -> AXWindow? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        let windows = (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        let main = windows.first { (attribute($0, kAXIdentifierAttribute) as? String) == mainWindowIdentifier } ?? windows.first
        guard let main else { return nil }
        var position = CGPoint.zero, size = CGSize.zero
        if let value = attribute(main, kAXPositionAttribute) { AXValueGetValue(value as! AXValue, .cgPoint, &position) } // swiftlint:disable:this force_cast
        if let value = attribute(main, kAXSizeAttribute) { AXValueGetValue(value as! AXValue, .cgSize, &size) } // swiftlint:disable:this force_cast
        var texts: [String] = []
        var hasButton = false
        func walk(_ element: AXUIElement, depth: Int) {
            guard depth < 8 else { return }
            switch attribute(element, kAXRoleAttribute) as? String {
            case kAXStaticTextRole?:
                if let text = attribute(element, kAXValueAttribute) as? String, !text.isEmpty { texts.append(text) }
            case kAXButtonRole?:
                hasButton = true
            default: break
            }
            for child in (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(child, depth: depth + 1) }
        }
        walk(main, depth: 0)
        return AXWindow(frame: CGRect(origin: position, size: size), texts: texts, hasButton: hasButton)
    }

    fileprivate static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    // MARK: Screenshot

    /// The window and the phone screen's rectangle in it, from a capture written nowhere.
    func measure() -> Result<[String: Any], Failure> {
        guard CGPreflightScreenCaptureAccess() else { return .failure(.permission("Screen Recording")) }
        let state: WindowState
        switch window() {
        case .failure(let failure): return .failure(failure)
        case .success(let found): state = found
        }
        var fields = state.fields
        if case .success(let image) = MirroringWindowCapture.image(window: state.window), state.frame.width > 0,
           let opaque = MirroringWindowCapture.opaqueBounds(image) {
            fields["content"] = Self.points(opaque, scale: Double(image.width) / state.frame.width)
        }
        return .success(fields)
    }

    private static func points(_ pixels: CGRect, scale: Double) -> [String: Any] {
        ["x": pixels.minX / scale, "y": pixels.minY / scale, "width": pixels.width / scale, "height": pixels.height / scale]
    }

    /// A PNG of the window at `file`; `crop`: only the phone's screen (the window's opaque pixels).
    func screenshot(to file: URL, crop: Bool) -> Result<[String: Any], Failure> {
        guard CGPreflightScreenCaptureAccess() else { return .failure(.permission("Screen Recording")) }
        let state: WindowState
        switch window() {
        case .failure(let failure): return .failure(failure)
        case .success(let found): state = found
        }
        let start = Date()
        let image: CGImage
        switch MirroringWindowCapture.image(window: state.window) {
        case .failure(let why): return .failure(.failed(why.description))
        case .success(let captured): image = captured
        }
        let scale = state.frame.width > 0 ? Double(image.width) / state.frame.width : 1
        let opaque = MirroringWindowCapture.opaqueBounds(image)
        let written = crop ? (opaque.flatMap { image.cropping(to: $0) } ?? image) : image
        let rep = NSBitmapImageRep(cgImage: written)
        guard let png = rep.representation(using: .png, properties: [:]) else { return .failure(.failed("could not encode the screenshot")) }
        do { try png.write(to: file, options: .atomic) } catch { return .failure(.failed("could not write \(file.path): \(error)")) }
        var fields: [String: Any] = state.fields
        fields["width"] = written.width
        fields["height"] = written.height
        fields["scale"] = scale
        fields["ms"] = Int(Date().timeIntervalSince(start) * 1000)
        if let opaque, scale > 0 {
            fields["content"] = Self.points(opaque, scale: scale)
        }
        return .success(fields)
    }

    // MARK: Input

    func perform(_ steps: [MirroringEventStep]) -> Result<[String: Any], Failure> {
        guard AXIsProcessTrusted() else { return .failure(.permission("Accessibility")) }
        let state: WindowState
        switch window() {
        case .failure(let failure): return .failure(failure)
        case .success(let found): state = found
        }
        // A prompt is not the phone: a tap there could press the person's Connect button.
        guard state.connected else { return .failure(state.promptKind == .inUse ? .inUse : .notConnected) }
        let poster = MirroringEventPoster(pid: state.pid, window: state.window, origin: state.frame.origin)
        for step in steps {
            if case .failure(let failure) = poster.post(step) { return .failure(failure) }
        }
        return .success(["posted": steps.count, "pid": Int(state.pid)])
    }
}

/// One step of a gesture, at window points (top-left of the window).
enum MirroringEventStep: Sendable, Equatable {
    case move(CGPoint)
    /// A press; `clicks` is the click count (2 for the second press of a double tap).
    case down(CGPoint, clicks: Int)
    case drag(CGPoint)
    case up(CGPoint, clicks: Int)
    case pause(milliseconds: Int)
    /// One key press: a virtual key code, CGEventFlags, and the text it types (nil for none).
    case key(code: UInt16, flags: UInt64, text: String?)
    /// The app menu item whose shortcut is `key` with `modifiers` (CGEventFlags), pressed through accessibility.
    case menu(key: String, flags: UInt64)
    case scroll(CGPoint, dx: Int32, dy: Int32)

    init?(fields: [String: Any]) {
        func number(_ key: String) -> Double? { (fields[key] as? NSNumber)?.doubleValue }
        let point = number("x").flatMap { x in number("y").map { CGPoint(x: x, y: $0) } }
        let clicks = (fields["clicks"] as? NSNumber)?.intValue ?? 1
        switch fields["kind"] as? String {
        case "move": guard let point else { return nil }; self = .move(point)
        case "down": guard let point else { return nil }; self = .down(point, clicks: clicks)
        case "drag": guard let point else { return nil }; self = .drag(point)
        case "up": guard let point else { return nil }; self = .up(point, clicks: clicks)
        case "pause":
            guard let ms = number("ms"), ms >= 0, ms <= 10000 else { return nil }
            self = .pause(milliseconds: Int(ms))
        case "key":
            guard let code = number("code"), code >= 0, code < 256 else { return nil }
            self = .key(code: UInt16(code), flags: UInt64(number("flags") ?? 0), text: fields["text"] as? String)
        case "menu":
            guard let key = fields["key"] as? String, !key.isEmpty else { return nil }
            self = .menu(key: key, flags: UInt64(number("flags") ?? 0))
        case "scroll":
            guard let point else { return nil }
            self = .scroll(point, dx: Int32(number("dx") ?? 0), dy: Int32(number("dy") ?? 0))
        default: return nil
        }
    }
}

/// Posts steps to one process, aimed at one window: the person's pointer never moves and the app is
/// never activated. Every mouse event names the window under the pointer (fields 91, 92) and its
/// point inside the window (`CGEventSetWindowLocation`) with the window number (field 51), which
/// AppKit needs to route a mouse event posted to a background process.
struct MirroringEventPoster: Sendable {
    let pid: pid_t
    let window: CGWindowID
    /// The window's top-left, global points.
    let origin: CGPoint

    private static let fieldClickState = CGEventField(rawValue: 1)!
    private static let fieldWindowNumber = CGEventField(rawValue: 51)!
    private static let fieldWindowUnderPointer = CGEventField(rawValue: 91)!
    private static let fieldWindowThatCanHandle = CGEventField(rawValue: 92)!

    func post(_ step: MirroringEventStep) -> Result<Void, IPhoneMirroring.Failure> {
        guard let source = CGEventSource(stateID: .privateState) else { return .failure(.failed("could not create an event source")) }
        switch step {
        case .move(let at): return mouse(.mouseMoved, at, clicks: 0, source)
        case .down(let at, let clicks): return mouse(.leftMouseDown, at, clicks: clicks, source)
        case .drag(let at): return mouse(.leftMouseDragged, at, clicks: 1, source)
        case .up(let at, let clicks): return mouse(.leftMouseUp, at, clicks: clicks, source)
        case .pause(let ms):
            // concurrency-allow: the worker's mirroring queue (never main) holds a press for its length.
            Thread.sleep(forTimeInterval: Double(ms) / 1000)
            return .success(())
        case .key(let code, let flags, let text):
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else {
                    return .failure(.failed("could not create a key event"))
                }
                event.flags = CGEventFlags(rawValue: flags)
                if let text, !text.isEmpty {
                    let units = Array(text.utf16)
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                }
                event.postToPid(pid)
            }
            return .success(())
        case .menu(let key, let flags):
            return MirroringMenu.press(pid: pid, key: key, flags: flags)
        case .scroll(let at, let dx, let dy):
            guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else {
                return .failure(.failed("could not create a scroll event"))
            }
            event.location = global(at)
            stamp(event, at)
            event.postToPid(pid)
            return .success(())
        }
    }

    private func global(_ local: CGPoint) -> CGPoint { CGPoint(x: origin.x + local.x, y: origin.y + local.y) }

    private func mouse(_ type: CGEventType, _ at: CGPoint, clicks: Int, _ source: CGEventSource) -> Result<Void, IPhoneMirroring.Failure> {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: global(at), mouseButton: .left) else {
            return .failure(.failed("could not create a mouse event"))
        }
        if clicks > 0 { event.setIntegerValueField(Self.fieldClickState, value: Int64(clicks)) }
        stamp(event, at)
        event.postToPid(pid)
        return .success(())
    }

    private func stamp(_ event: CGEvent, _ local: CGPoint) {
        event.setIntegerValueField(Self.fieldWindowNumber, value: Int64(window))
        event.setIntegerValueField(Self.fieldWindowUnderPointer, value: Int64(window))
        event.setIntegerValueField(Self.fieldWindowThatCanHandle, value: Int64(window))
        MirroringWindowLocation.set(event, local)
    }
}

/// `CGEventSetWindowLocation` (CoreGraphics, not in its headers): the event's point inside its window.
enum MirroringWindowLocation {
    private typealias Setter = @convention(c) (CGEvent, CGPoint) -> Void
    private static let setter: Setter? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation") else { return nil } // RTLD_DEFAULT
        return unsafeBitCast(symbol, to: Setter.self)
    }()

    static func set(_ event: CGEvent, _ local: CGPoint) { setter?(event, local) }
}

/// The app's menu items by shortcut, pressed through accessibility (never by activating the app).
enum MirroringMenu {
    /// kAXMenuItemModifiers bits: 1 shift, 2 option, 4 control, 8 no command.
    static func axModifiers(_ flags: UInt64) -> Int {
        let flags = CGEventFlags(rawValue: flags)
        var bits = 0
        if flags.contains(.maskShift) { bits |= 1 }
        if flags.contains(.maskAlternate) { bits |= 2 }
        if flags.contains(.maskControl) { bits |= 4 }
        if !flags.contains(.maskCommand) { bits |= 8 }
        return bits
    }

    static func press(pid: pid_t, key: String, flags: UInt64) -> Result<Void, IPhoneMirroring.Failure> {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2)
        guard let bar = IPhoneMirroring.attribute(app, kAXMenuBarAttribute) else { return .failure(.failed("iPhone Mirroring has no menu bar")) }
        let wanted = axModifiers(flags)
        var found: AXUIElement?
        func walk(_ element: AXUIElement, depth: Int) {
            guard found == nil, depth < 6 else { return }
            if (IPhoneMirroring.attribute(element, kAXRoleAttribute) as? String) == kAXMenuItemRole,
               let char = IPhoneMirroring.attribute(element, kAXMenuItemCmdCharAttribute) as? String,
               char.caseInsensitiveCompare(key) == .orderedSame,
               ((IPhoneMirroring.attribute(element, kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue ?? 0) == wanted {
                found = element
                return
            }
            for child in (IPhoneMirroring.attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(child, depth: depth + 1) }
        }
        walk(bar as! AXUIElement, depth: 0) // swiftlint:disable:this force_cast
        guard let item = found else { return .failure(.failed("iPhone Mirroring has no menu item for that shortcut")) }
        if (IPhoneMirroring.attribute(item, kAXEnabledAttribute) as? Bool) == false {
            return .failure(.failed("that iPhone Mirroring command is unavailable now (is the phone connected?)"))
        }
        let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
        return result == .success ? .success(()) : .failure(.failed("pressing the menu item failed (\(result.rawValue))"))
    }
}
