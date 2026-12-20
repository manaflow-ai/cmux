import CmuxNextCompat
public import Foundation
import os

private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "phone.cable")

/// The `cable` real-iPhone driver (plans/cmux-next/iphone-wired-stream.md): touches, buttons and keys through Xcode's
/// CoreDevice, which `cmux-iphone-cable` loads (``CableHelping``); no AssistiveTouch and no Bluetooth. The phone needs
/// Xcode installed and opened once, Trust and Developer Mode; it is reached over the cable or, once paired, the local
/// network. Screen: ``IPhoneCableScreen`` (the live capture's newest frame, else stills through the helper's session,
/// devicectl's as the fallback).
///
/// This side is thin: `cmux-phone-core` (cable.rs) reads the helper's answers into readiness (`cable_readiness`) and
/// plans each input as timed events (`cable_plan`), with the phone's keyboard layout; the helper sends them. Anything
/// unexpected (no helper, an Xcode newer than the shim knows, a shim of another ABI, rules that do not answer) makes
/// the driver unavailable, so Automatic stays on Bluetooth.
public final class CableIPhoneDriver: IPhoneDeviceDriver, Sendable {
    public let kind = IPhoneDriverKind.cable
    let helper: any CableHelping
    let runner: any PhoneCommandRunning
    let screen: any IPhoneCableScreen
    private let readLockdown: @Sendable (String) async -> LockdownValues?
    private struct State {
        /// Phones' lockdown values (their language picks the keyboard layout); a phone that gave none is asked again
        /// after ``lockdownRetry``, so a phone reached over the network doesn't wait for lockdown on every input.
        var lockdown: [String: (values: LockdownValues?, read: ContinuousClock.Instant)] = [:]
    }

    private let state = Mutex(State())
    static let lockdownRetry: Duration = .seconds(60)
    /// The helper's own answers (hello, devices, open) come at once or not at all; a run takes its plan's length.
    static let answerDeadline: Duration = .seconds(20)

    /// `helper`: the bundled `cmux-iphone-cable`. `capture`: the phone's live capture (the Computer Use helper's), whose
    /// newest frame is each screenshot. `screen`: another source; without it and `capture`, the helper's stills
    /// (devicectl's as the fallback).
    public convenience init(helper: any CableHelping, runner: any PhoneCommandRunning, capture: IPhoneLiveCapture? = nil,
                            screen: (any IPhoneCableScreen)? = nil) {
        let stills = CableSessionScreen(helper: helper, fallback: DevicectlStillScreen(runner: runner))
        let live = capture.map { CableLiveScreen(capture: $0, fallback: stills) }
        self.init(helper: helper, runner: runner, screen: screen ?? live ?? stills, lockdown: { udid in
            await Task.detached(priority: .userInitiated) { LockdownValues.read(udid: udid) }.value
        })
    }

    init(helper: any CableHelping, runner: any PhoneCommandRunning, screen: (any IPhoneCableScreen)?,
         lockdown: @escaping @Sendable (String) async -> LockdownValues?) {
        self.helper = helper
        self.runner = runner
        self.screen = screen ?? CableSessionScreen(helper: helper, fallback: DevicectlStillScreen(runner: runner))
        readLockdown = lockdown
    }

    // MARK: readiness

    public func readiness(_ udid: String) async -> IPhoneDriverReadiness {
        var fields: [String: Any] = ["udid": udid]
        guard let hello = await ask(["op": "hello"]) else { return Self.readiness(nil) }
        fields["hello"] = hello
        if hello["loaded"] as? Bool == true, let devices = await ask(["op": "devices"]), devices["ok"] as? Bool == true {
            fields["devices"] = devices["devices"] ?? [Any]()
        }
        var answer = Self.answer(fields)
        // CoreDevice knows the phone: open its session now (it stays open), so the first input is fast.
        if answer == .needsSetup(.connect), let opened = await ask(["op": "open", "udid": udid]) {
            if opened["ok"] as? Bool != true { logger.info("cable open failed: \(String(describing: opened["error"]), privacy: .public)") }
            fields["open"] = opened
            answer = Self.answer(fields)
        }
        return Self.readiness(answer)
    }

    /// `cmux-phone-core`'s `cable_readiness`; nil when the rules do not answer (an app FFI from before them).
    static func answer(_ fields: [String: Any]) -> Answer? {
        try? PhoneRules.reply(Answer.self, "cable_readiness", fields, what: "the Cable driver's readiness")
    }

    /// The person's step for an answer; no answer is unavailable.
    static func readiness(_ answer: Answer?) -> IPhoneDriverReadiness {
        switch answer {
        case .ready: .ready
        case .needsSetup(.xcode): .needsSetup(CableStrings.xcode)
        case .needsSetup(.trust): .needsSetup(BluetoothStrings.connectCable)
        case .needsSetup(.connect): .needsSetup(CableStrings.connect)
        case .unavailable(.helperMissing): .unavailable(CableStrings.helperMissing)
        case .unavailable(.incompatible): .unavailable(CableStrings.incompatible)
        case .unavailable(.failed), nil: .unavailable(CableStrings.failed)
        }
    }

    /// `cable_readiness`'s answer (cable.rs `Readiness`).
    enum Answer: Decodable, Equatable {
        enum Step: String, Decodable { case xcode, trust, connect }
        enum Why: String, Decodable {
            case helperMissing = "helper_missing"
            case incompatible, failed
        }
        case ready
        case needsSetup(Step)
        case unavailable(Why)

        private enum Keys: String, CodingKey { case state, step, why }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            switch try c.decode(String.self, forKey: .state) {
            case "ready": self = .ready
            case "needs_setup": self = .needsSetup(try c.decode(Step.self, forKey: .step))
            default: self = .unavailable((try? c.decode(Why.self, forKey: .why)) ?? .failed)
            }
        }
    }

    // MARK: screen

    public func screenshot(_ udid: String, to file: URL) async throws {
        try await screen.screenshot(udid, to: file)
    }

    public func screenPoints(_ udid: String) async throws -> PhonePoint {
        try await screen.screenPoints(udid)
    }

    // MARK: input

    public func send(_ input: PhoneInput, to udid: String) async throws {
        switch input {
        case .launch(let target):
            return try await launch(BluetoothIPhoneDriver.launchCommand(target: target, url: nil, udid: udid), what: "launch")
        case .openURL(let url):
            return try await launch(BluetoothIPhoneDriver.launchCommand(target: nil, url: url, udid: udid), what: "open_url")
        default:
            break
        }
        let size = try await screenPoints(udid)
        // The phone's language picks the keyboard layout text is typed with (a German phone reads the U.S. Z key as y).
        var fields: [String: Any] = await lockdown(udid)?.keyboardFields ?? [:]
        fields["input"] = input.wire
        fields["screen"] = [size.x, size.y]
        let plan: Plan
        do {
            plan = try PhoneRules.reply(Plan.self, "cable_plan", fields, what: "the Cable input")
        } catch let refusal as PhoneRules.Refusal where refusal.kind == "outside_screen" {
            throw PhoneError.outsideScreen
        } catch is PhoneRules.Refusal {
            throw PhoneError.unsupported(mode: .device, what: "\(input.kind) (cable driver)")
        }
        if let text = plan.paste {
            try await paste(text, then: plan.steps, on: udid)
        } else {
            try await run(plan.steps, on: udid)
        }
    }

    /// `devicectl device process launch` (Developer Mode is Cable's own step, so it is there).
    private func launch(_ command: [String]?, what: String) async throws {
        guard let command else { throw PhoneError.unsupported(mode: .device, what: "\(what) (cable driver)") }
        let result = try await runner.run(command, stdin: nil, deadline: .seconds(30))
        guard result.status == 0 else {
            throw PhoneError.commandFailed(command: "devicectl launch", status: result.status, stderr: result.stderr)
        }
    }

    /// Has the helper send `steps` to `udid`, keeping their timing.
    func run(_ steps: [Plan.Step], on udid: String) async throws {
        guard !steps.isEmpty else { return }
        let length = steps.reduce(0) { $0 + $1.afterMS }
        let request: [String: Any] = ["op": "run", "udid": udid, "steps": steps.map(\.json)]
        guard let answer = await ask(request, deadline: Self.answerDeadline + .milliseconds(length)) else {
            throw PhoneError.driverNotReady(kind: .cable, why: .unavailable(CableStrings.failed))
        }
        guard answer["ok"] as? Bool == true else {
            logger.info("cable run failed: \(String(describing: answer["error"]), privacy: .public)")
            throw PhoneError.driverNotReady(kind: .cable, why: .needsSetup(CableStrings.connect))
        }
    }

    /// Text no key types, or long text: on the phone's pasteboard, Command-V (`steps`), then the pasteboard's text as it
    /// was (when it had text).
    private func paste(_ text: String, then steps: [Plan.Step], on udid: String) async throws {
        let saved = try? await runner.run(["devicectl", "device", "pasteboard", "paste", "--device", udid, "--quiet"],
                                          stdin: nil, deadline: .seconds(20))
        let copy = ["devicectl", "device", "pasteboard", "copy", "--device", udid, "--quiet"]
        let result = try await runner.run(copy, stdin: Data(text.utf8), deadline: .seconds(20))
        guard result.status == 0 else {
            throw PhoneError.commandFailed(command: "devicectl pasteboard copy", status: result.status, stderr: result.stderr)
        }
        try await run(steps, on: udid)
        if let saved, saved.status == 0, !saved.stdout.isEmpty {
            _ = try? await runner.run(copy, stdin: saved.stdout, deadline: .seconds(20))
        }
    }

    private func lockdown(_ udid: String) async -> LockdownValues? {
        if let known = state.withLock({ $0.lockdown[udid] }),
           known.values != nil || ContinuousClock.now - known.read < Self.lockdownRetry {
            return known.values
        }
        let values = await readLockdown(udid)
        state.withLock { $0.lockdown[udid] = (values, .now) }
        return values
    }

    /// One helper request's answer object; nil when the helper is missing, ended, timed out or answered no object.
    private func ask(_ request: [String: Any], deadline: Duration = CableIPhoneDriver.answerDeadline) async -> [String: Any]? {
        guard let data = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        let answer: Data
        do {
            answer = try await helper.call(data, deadline: deadline)
        } catch {
            logger.info("cable helper: \(String(describing: error), privacy: .public)")
            return nil
        }
        let object = try? JSONSerialization.jsonObject(with: answer)
        return object as? [String: Any]
    }

    /// `cable_plan`'s answer: the helper's steps as they are, and text to paste first.
    struct Plan: Decodable {
        struct Step: Codable {
            struct Touch: Codable { let x: Double; let y: Double; let phase: String; let edge: String }
            struct Key: Codable { let usage: Int; let down: Bool }
            struct Button: Codable { let page: Int; let usage: Int; let down: Bool }
            var touch: Touch?
            var key: Key?
            var button: Button?
            let afterMS: Int
            enum CodingKeys: String, CodingKey {
                case touch, key, button
                case afterMS = "after_ms"
            }

            /// The step as the helper reads it.
            var json: Any {
                (try? JSONEncoder().encode(self)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [:]
            }
        }
        let steps: [Step]
        var paste: String?
    }
}
