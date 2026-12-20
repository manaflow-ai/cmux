import CmuxNextCompat
public import Foundation

/// Where the Cable driver's screen comes from: a still for each screenshot and the screen's size in points. The app's
/// driver uses ``CableLiveScreen`` (the newest frame of the phone's live capture, through the Computer Use helper),
/// which falls back to ``CableSessionScreen`` (stills through the helper's open CoreDevice session, devicectl's when it
/// can't). Input does not change with the screen (CoreDevice's own media stream needs an entitlement only Apple's apps
/// hold: plans/cmux-next/iphone-wired-stream.md; the live capture is the screen capture device QuickTime records).
public protocol IPhoneCableScreen: Sendable {
    /// Writes a PNG of the screen to `file`.
    func screenshot(_ udid: String, to file: URL) async throws
    /// The lit screen in points, as turned.
    func screenPoints(_ udid: String) async throws -> PhonePoint
    /// The lit display's id, when the source knows one (nil: the main display).
    func displayID(_ udid: String) async -> String?
}

extension IPhoneCableScreen {
    public func displayID(_ udid: String) async -> String? { nil }
}

/// Stills through the helper's open CoreDevice session (its `screenshot` op): no process per still, and the session
/// input already opened. Whatever fails there (a helper that is not loaded or predates the op, a dropped session) takes
/// the still from devicectl instead. The size in points is devicectl's display read either way.
public final class CableSessionScreen: IPhoneCableScreen, Sendable {
    static let deadline: Duration = .seconds(10)
    private let helper: any CableHelping
    private let fallback: any IPhoneCableScreen

    public init(helper: any CableHelping, fallback: any IPhoneCableScreen) {
        self.helper = helper
        self.fallback = fallback
    }

    public func screenshot(_ udid: String, to file: URL) async throws {
        if await captured(udid, to: file) { return }
        try await fallback.screenshot(udid, to: file)
    }

    public func screenPoints(_ udid: String) async throws -> PhonePoint {
        try await fallback.screenPoints(udid)
    }

    /// Whether the helper wrote the still.
    private func captured(_ udid: String, to file: URL) async -> Bool {
        var request: [String: Any] = ["op": "screenshot", "udid": udid, "path": file.path]
        request["display"] = await fallback.displayID(udid)
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              let answer = try? await helper.call(data, deadline: Self.deadline),
              let object = (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any] else { return false }
        return object["ok"] as? Bool == true && FileManager.checked.fileExists(atPath: file.path)
    }
}

/// The phone's screen through `devicectl device capture screenshot` and `device info displays`. A display read is
/// used as it is for ``fresh``; an older one is used at once and read again behind it, so a rotation shows from the
/// next input on without every input waiting on devicectl (about 1.7 s).
public final class DevicectlStillScreen: IPhoneCableScreen, Sendable {
    static let fresh: Duration = .seconds(2)

    private struct Display: Decodable, Sendable {
        let width: Double
        let height: Double
        /// The lit display's id, when devicectl names one (a foldable's primary display is the outer one).
        let display: String?
    }

    private struct State {
        var displays: [String: (display: Display, read: ContinuousClock.Instant)] = [:]
        var refreshing: Set<String> = []
    }

    private let runner: any PhoneCommandRunning
    private let state = Mutex(State())

    public init(runner: any PhoneCommandRunning) {
        self.runner = runner
    }

    public func screenshot(_ udid: String, to file: URL) async throws {
        let named = try await display(udid).display.map { ["--display-unique-id", $0] } ?? []
        let result = try await runner.run(["devicectl", "device", "capture", "screenshot", "--device", udid] + named
                                          + ["--destination", file.path, "--quiet"], stdin: nil, deadline: .seconds(60))
        guard result.status == 0 else {
            throw PhoneError.commandFailed(command: "devicectl screenshot", status: result.status, stderr: result.stderr)
        }
    }

    public func displayID(_ udid: String) async -> String? {
        try? await display(udid).display
    }

    public func screenPoints(_ udid: String) async throws -> PhonePoint {
        let display = try await display(udid)
        return PhonePoint(x: display.width, y: display.height)
    }

    private func display(_ udid: String) async throws -> Display {
        guard let known = state.withLock({ $0.displays[udid] }) else { return try await read(udid) }
        if ContinuousClock.now - known.read > Self.fresh, state.withLock({ $0.refreshing.insert(udid).inserted }) {
            // task-owner: one background read per phone at a time; it ends with devicectl's answer (20 s at most).
            Task { [self] in
                defer { _ = state.withLock { $0.refreshing.remove(udid) } }
                _ = try? await read(udid)
            }
        }
        return known.display
    }

    private func read(_ udid: String) async throws -> Display {
        let result = try await runner.run(["devicectl", "device", "info", "displays", "--device", udid, "--json-output", "-",
                                           "--quiet"], stdin: nil, deadline: .seconds(20))
        guard result.status == 0 else {
            throw PhoneError.commandFailed(command: "devicectl displays", status: result.status, stderr: result.stderr)
        }
        let display = try PhoneRules.reply(Display.self, "bluetooth_display_points", ["output": PhoneRules.text(result.stdout)],
                                           what: "the iPhone's screen size")
        state.withLock { $0.displays[udid] = (display, .now) }
        return display
    }
}
