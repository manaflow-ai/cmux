public import Foundation
import CmuxNextCompat

/// How the driver reaches the process that captures and drives iPhone Mirroring: the Computer Use
/// helper, which already holds Screen Recording and Accessibility (cmux Remote's worker). The app's
/// host is ``MirroringHostCall`` over `CmuxRemoteService.iphoneMirroring` (`remote-host-call
/// computer_use.iphone_mirroring`). One JSON object in, one out.
public protocol MirroringHosting: Sendable {
    /// Sends `request` (`{"op": ...}`) and returns the helper's answer fields. Throws ``MirroringHostError``.
    func call(_ request: Data) async throws -> Data
}

/// A ``MirroringHosting`` over one call: the app passes cmux Remote's `iphoneMirroring(_:)`. A refusal's
/// text becomes a ``MirroringHostError`` (``MirroringHostError/parse(_:)``).
public struct MirroringHostCall: MirroringHosting {
    let send: @Sendable (Data) async throws -> Data
    public init(_ send: @escaping @Sendable (Data) async throws -> Data) { self.send = send }

    public func call(_ request: Data) async throws -> Data {
        do { return try await send(request) } catch let error as MirroringHostError { throw error } catch {
            throw MirroringHostError.parse(String(describing: error))
        }
    }
}

/// What the helper refused, by its code (`mirroring_not_running`, `mirroring_no_window`, `mirroring_in_use`,
/// `mirroring_not_connected`, `permission`, ...).
public struct MirroringHostError: Error, Sendable, Hashable, CustomStringConvertible {
    public var code: String
    public var message: String
    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "\(code): \(message)" }
    /// The helper is not running (Computer Use off, no cmux Remote).
    public static let unavailable = "remote_host_unavailable"

    /// A refusal as the daemon passes it on ("<code>: <message>", sometimes inside a longer text); a
    /// text with no code reads as ``unavailable``.
    public static func parse(_ text: String) -> MirroringHostError {
        let text = HostRefusalText.body(text)
        let codes = ["mirroring_not_running", "mirroring_no_window", "mirroring_in_use", "mirroring_not_connected",
                     "permission", "bad_request", "failed",
                     "worker_unavailable", "unknown_method", "origin.forbidden"]
        for code in codes {
            if let range = text.range(of: code + ": ") {
                return MirroringHostError(code: code, message: String(text[range.upperBound...]))
            }
        }
        return MirroringHostError(code: unavailable, message: text)
    }
}

/// The `mirroring` driver: a real iPhone through macOS's iPhone Mirroring window. Frames are
/// ScreenCaptureKit stills of the window, cropped to the phone's screen; input is mouse and key events
/// posted to iPhone Mirroring's process and its View menu commands, so the app is never activated and
/// the person's pointer and keyboard are left alone (measured on a stand-in window, 2026-12-10: taps,
/// double taps, drags, keys, scrolls and menu commands all arrive while the app stays in the background).
///
/// iPhone Mirroring shows one phone at a time, chosen on the Mac (System Settings > Desktop & Dock >
/// iPhone) and approved on the phone; the window does not say which phone it shows once connected. The
/// driver is ready for `mirroredPhone` only (the UDID the person set up; nil: whichever phone is
/// connected, which suits a Mac with one iPhone).
///
/// iPhone Mirroring that is not running is ready: the first screenshot or action asks the helper to start it
/// hidden and in the background (never fronted) and waits for its window (the helper's `launch`, woken by the
/// app's own accessibility notifications). Whether it is set up with a phone shows only in its window, so a
/// Mac that never set it up reads as needing setup once it has run.
public struct MirroringIPhoneDriver: IPhoneDeviceDriver {
    public var kind: IPhoneDriverKind { .mirroring }
    let host: any MirroringHosting
    let mirroredPhone: @Sendable () async -> String?
    /// The phone's screen in points, when the app knows it (a model table, a devicectl screenshot).
    let knownScreen: @Sendable (String) async -> PhonePoint?
    private let cache = GeometryCache()

    struct Cached: Sendable, Hashable {
        var window: PhonePoint
        var geometry: MirroringGeometry
    }

    /// The last measured geometry, shared by copies of the driver.
    final class GeometryCache: Sendable {
        private let state = Mutex<Cached?>(nil)
        var value: Cached? {
            get { state.withLock { $0 } }
            set { state.withLock { $0 = newValue } }
        }
    }

    /// `mirroredPhone`: the UDID iPhone Mirroring is set up with (nil: any). `knownScreen`: a phone's screen
    /// in points when the app knows it (nil: the mirrored screen's own size stands in).
    public init(host: any MirroringHosting, mirroredPhone: @escaping @Sendable () async -> String?,
                knownScreen: @escaping @Sendable (String) async -> PhonePoint?) {
        self.host = host
        self.mirroredPhone = mirroredPhone
        self.knownScreen = knownScreen
    }

    // MARK: IPhoneDeviceDriver

    public func readiness(_ udid: String) async -> IPhoneDriverReadiness {
        if let mirrored = await mirroredPhone(), mirrored != udid { return .unavailable(MirroringStrings.otherPhone) }
        do {
            let window = try await state()
            return window.connected ? .ready : .needsSetup(Self.step(for: window.prompt))
        } catch let error as MirroringHostError {
            return Self.readiness(for: error)
        } catch {
            return .unavailable(MirroringStrings.helperOff)
        }
    }

    /// The step a person takes for a helper refusal (the detail stays in the logs).
    static func readiness(for error: MirroringHostError) -> IPhoneDriverReadiness {
        switch error.code {
        // Not running: ready to start (the first call launches it hidden). Running with no window: open it.
        case "mirroring_not_running": .ready
        case "mirroring_no_window": .needsSetup(MirroringStrings.open)
        case "mirroring_in_use": .needsSetup(MirroringStrings.lockPhone)
        case "mirroring_not_connected": .needsSetup(MirroringStrings.connect)
        case "permission": .needsSetup(MirroringStrings.permission)
        case MirroringHostError.unavailable, "unknown_method", "worker_unavailable": .unavailable(MirroringStrings.helperOff)
        default: .needsSetup(MirroringStrings.open)
        }
    }

    /// The person's step for a window that shows a prompt, not the phone (`prompt_kind`).
    static func step(for prompt: String?) -> String {
        prompt == "in_use" ? MirroringStrings.lockPhone : MirroringStrings.connect
    }

    /// What an action or screenshot throws for a helper refusal: one sentence for the person (PhoneErrorCopy).
    static func phoneError(for error: MirroringHostError) -> PhoneError {
        switch error.code {
        case "mirroring_in_use": .mirroringPaused
        case "mirroring_not_running", "mirroring_no_window": .driverNotReady(kind: .mirroring, why: .needsSetup(MirroringStrings.open))
        default: .driverNotReady(kind: .mirroring, why: readiness(for: error))
        }
    }

    /// What an action throws for a window that shows no phone.
    static func notConnected(_ prompt: String?) -> PhoneError {
        prompt == "in_use" ? .mirroringPaused : .driverNotReady(kind: .mirroring, why: .needsSetup(MirroringStrings.connect))
    }

    public func screenshot(_ udid: String, to file: URL) async throws {
        let answer = try await live(["op": "screenshot", "path": file.path, "crop": true])
        // A paused mirror shows its prompt, not the phone: say how to resume it. Other prompts are the picture.
        if answer["prompt_kind"] as? String == "in_use" { throw PhoneError.mirroringPaused }
        guard let window = Self.size(answer["frame"]) else { throw PhoneError.unreadable(what: "the iPhone Mirroring window") }
        remember(window: window, opaque: Self.rect(answer["content"]), known: await knownScreen(udid))
    }

    public func screenPoints(_ udid: String) async throws -> PhonePoint {
        try await geometry(udid).device
    }

    public func send(_ input: PhoneInput, to udid: String) async throws {
        let steps: [MirroringStep]
        switch input {
        case .tap(let point): steps = try await plan(udid).tap(point)
        case .swipe(let from, let to, let seconds): steps = try await plan(udid).drag(from: from, to: to, seconds: seconds)
        case .text(let text): steps = MirroringGesturePlan.text(text)
        case .button(let button):
            guard let commands = MirroringGesturePlan.button(button) else {
                throw PhoneError.unsupported(mode: .device, what: "the \(button.rawValue) button (mirroring driver)")
            }
            steps = commands
        default:
            throw PhoneError.unsupported(mode: .device, what: "\(input.kind) (mirroring driver)")
        }
        try await perform(steps)
    }

    /// Posts `steps` (window points) to iPhone Mirroring. Double taps, long presses, drags and keys use
    /// ``MirroringGesturePlan`` and come here until PhoneInput carries them.
    public func perform(_ steps: [MirroringStep]) async throws {
        _ = try await live(["op": "perform", "steps": steps.map(\.fields)])
    }

    /// The gesture plan for the phone's current geometry.
    public func plan(_ udid: String) async throws -> MirroringGesturePlan {
        MirroringGesturePlan(geometry: try await geometry(udid))
    }

    // MARK: Geometry

    /// The mirrored screen's geometry: measured once per window size (a capture finds the opaque screen).
    public func geometry(_ udid: String) async throws -> MirroringGeometry {
        let window = try await liveWindow()
        if let cached = cache.value, cached.window == window.size { return cached.geometry }
        let answer = try await live(["op": "window", "content": true])
        return remember(window: Self.size(answer["frame"]) ?? window.size, opaque: Self.rect(answer["content"]),
                        known: await knownScreen(udid))
    }

    @discardableResult
    private func remember(window: PhonePoint, opaque: PhoneRect?, known: PhonePoint?) -> MirroringGeometry {
        let geometry = MirroringGeometry.of(window: window, opaque: opaque, known: known)
        cache.value = Cached(window: window, geometry: geometry)
        return geometry
    }

    struct WindowState: Sendable, Hashable {
        var size: PhonePoint
        var connected: Bool
        /// What the window's prompt asks (`in_use`, `unlock`, `connect`, `unknown`; nil from an older helper).
        var prompt: String?
    }

    /// The window as it is; never starts iPhone Mirroring (readiness only looks).
    func state() async throws -> WindowState {
        try Self.windowState(try await call(["op": "window"]))
    }

    /// The window showing the phone, starting iPhone Mirroring first when it is not running. Throws the
    /// person's step (a ``PhoneError``) when no phone shows.
    func liveWindow() async throws -> WindowState {
        let window: WindowState
        do { window = try Self.windowState(try await call(["op": "window"])) } catch let error as MirroringHostError where Self.notRunning(error) {
            window = try await launch()
        } catch let error as MirroringHostError {
            throw Self.phoneError(for: error)
        }
        guard window.connected else { throw Self.notConnected(window.prompt) }
        return window
    }

    /// Asks the helper to start iPhone Mirroring hidden and answer once its window has settled.
    private func launch() async throws -> WindowState {
        do {
            let answer = try await call(["op": "launch", "wait_ms": Self.launchWaitMilliseconds])
            // A helper from before the wait answers `{launched}` only: look at the window once.
            if answer["frame"] == nil { return try Self.windowState(try await call(["op": "window"])) }
            return try Self.windowState(answer)
        } catch let error as MirroringHostError {
            throw Self.phoneError(for: error)
        }
    }

    /// How long the helper waits for a started iPhone Mirroring's window to show the phone.
    static let launchWaitMilliseconds = 12_000

    /// `request` to the helper; when iPhone Mirroring is not running, starts it and asks once more.
    /// Refusals become the person's step (``phoneError(for:)``).
    private func live(_ request: [String: Any]) async throws -> [String: Any] {
        do {
            return try await call(request)
        } catch let error as MirroringHostError where Self.notRunning(error) {
            let window = try await launch()
            guard window.connected else { throw Self.notConnected(window.prompt) }
            do { return try await call(request) } catch let error as MirroringHostError { throw Self.phoneError(for: error) }
        } catch let error as MirroringHostError {
            throw Self.phoneError(for: error)
        }
    }

    static func notRunning(_ error: MirroringHostError) -> Bool { error.code == "mirroring_not_running" }

    static func windowState(_ answer: [String: Any]) throws -> WindowState {
        guard let size = size(answer["frame"]) else { throw PhoneError.unreadable(what: "the iPhone Mirroring window") }
        return WindowState(size: size, connected: answer["connected"] as? Bool ?? false, prompt: answer["prompt_kind"] as? String)
    }

    // MARK: Wire

    private func call(_ request: [String: Any]) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: request)
        let reply = try await host.call(data)
        guard let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            throw PhoneError.unreadable(what: "the iPhone Mirroring helper's answer")
        }
        return object
    }

    static func size(_ value: Any?) -> PhonePoint? {
        guard let rect = rect(value) else { return nil }
        return PhonePoint(x: rect.width, y: rect.height)
    }

    static func rect(_ value: Any?) -> PhoneRect? {
        guard let fields = value as? [String: Any] else { return nil }
        func number(_ key: String) -> Double? { (fields[key] as? NSNumber)?.doubleValue }
        guard let x = number("x"), let y = number("y"), let width = number("width"), let height = number("height"),
              width > 0, height > 0 else { return nil }
        return PhoneRect(x: x, y: y, width: width, height: height)
    }
}
