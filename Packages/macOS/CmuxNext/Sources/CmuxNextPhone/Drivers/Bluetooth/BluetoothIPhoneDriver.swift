import CmuxNextCompat
public import Foundation
import os

private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "phone.bluetooth")

/// The `bluetooth` real-iPhone driver (plans/cmux-next/iphone-use.md): no Developer Mode and nothing installed on the
/// phone. Input: the Mac presents itself to the phone as a Bluetooth keyboard and pointer over the Bluetooth pairing the
/// Mac and the phone already share, and reconnects on its own (no prompt on the phone). The keyboard works at once; the
/// pointer drives the touch screen once AssistiveTouch is on. Screen: the phone's capture device over USB, else
/// `devicectl`'s screenshot. Which reports perform an input is `cmux-phone-core`'s `bluetooth_hid` plan.
///
/// The keyboard and pointer layout is the one iOS caches per Mac (see `cmux-phone-core` bluetooth_hid::REPORT_MAP);
/// a tap is an absolute pointer press, Home is the swipe up from the bottom edge.
///
/// Process: the parts that need a system grant (the Bluetooth HID link, the Camera-class capture device) run in the
/// Computer Use helper, which already holds Screen Recording and Accessibility, reached through ``BluetoothHosting``
/// (cmux Remote's `IPhoneBluetooth`), so the person is never asked twice. This side plans every input, reads the
/// phone's lockdown values and runs `devicectl`; it asks for no grant itself.
public final class BluetoothIPhoneDriver: IPhoneDeviceDriver, Sendable {
    public let kind = IPhoneDriverKind.bluetooth
    let runner: any PhoneCommandRunning
    private let host: any BluetoothHosting
    private let readLockdown: @Sendable (String) async -> LockdownValues?
    private struct State {
        var phones: [String: LockdownValues] = [:]
        /// Measured pointer mappings per phone, as the JSON `bluetooth_hid_fit` answered.
        var pointer: [String: Data] = [:]
        /// The lit display last read per phone, and when: every input and screenshot needs it, and devicectl takes
        /// about 1.7 s to answer, which made each gesture from the phone pane land late (2026-12-18).
        var displays: [String: (size: ScreenSize, read: ContinuousClock.Instant)] = [:]
        /// Phones whose display is being read again in the background.
        var refreshing: Set<String> = []
    }

    /// How long a display read is used as it is; an older one is still used at once and read again behind it, so a
    /// rotation shows from the next input on.
    static let displayFresh: Duration = .seconds(2)

    private let state = Mutex(State())

    /// `host`: the Computer Use helper's Bluetooth side. `lockdown`: how a wired phone's values are read (tests).
    public convenience init(host: any BluetoothHosting, runner: any PhoneCommandRunning) {
        self.init(host: host, runner: runner, lockdown: { udid in
            await Task.detached(priority: .userInitiated) { LockdownValues.read(udid: udid) }.value
        })
    }

    init(host: any BluetoothHosting, runner: any PhoneCommandRunning,
         lockdown: @escaping @Sendable (String) async -> LockdownValues?) {
        self.host = host
        self.runner = runner
        readLockdown = lockdown
    }

    public func readiness(_ udid: String) async -> IPhoneDriverReadiness {
        do {
            try await startLink()
        } catch let error as BluetoothHostError {
            logger.info("HID link did not start: \(error.description, privacy: .public)")
            return Self.readiness(for: error)
        } catch {
            logger.error("HID link did not start: \(String(describing: error), privacy: .public)")
            return .unavailable(BluetoothStrings.unavailable)
        }
        guard let phone = await lockdown(udid) else { return .needsSetup(BluetoothStrings.connectCable) }
        if await connected(to: phone) { return .ready }
        return .needsSetup(BluetoothStrings.pair)
    }

    /// The step a person takes for a helper refusal (the detail stays in the logs).
    static func readiness(for error: BluetoothHostError) -> IPhoneDriverReadiness {
        switch error.code {
        case "permission": .needsSetup(BluetoothStrings.permission)
        case "bluetooth_off": .unavailable(BluetoothStrings.macBluetoothOff)
        case BluetoothHostError.outdated: .unavailable(BluetoothStrings.helperOutdated)
        case BluetoothHostError.unavailable, "unknown_method", "worker_unavailable", "origin.forbidden":
            .unavailable(BluetoothStrings.helperOff)
        default: .unavailable(BluetoothStrings.unavailable)
        }
    }

    public func screenshot(_ udid: String, to file: URL) async throws {
        if let phone = await lockdown(udid) {
            do {
                _ = try await call(["op": "capture", "udid": udid, "device_name": phone.deviceName, "path": file.path])
                return
            } catch {
                logger.info("capture device gave no frame, using devicectl: \(String(describing: error), privacy: .public)")
            }
        }
        // A foldable's primary display is the outer one, dark while it is open: name the lit one.
        let display = try await litDisplay(udid).display
        let named = display.map { ["--display-unique-id", $0] } ?? []
        let result = try await runner.run(["devicectl", "device", "capture", "screenshot", "--device", udid] + named
                                          + ["--destination", file.path, "--quiet"], stdin: nil, deadline: .seconds(60))
        guard result.status == 0 else {
            throw PhoneError.commandFailed(command: "devicectl screenshot", status: result.status, stderr: result.stderr)
        }
    }

    public func screenPoints(_ udid: String) async throws -> PhonePoint {
        let size = try await litDisplay(udid)
        return PhonePoint(x: size.width, y: size.height)
    }

    private func litDisplay(_ udid: String) async throws -> ScreenSize {
        guard let known = state.withLock({ $0.displays[udid] }) else { return try await readDisplay(udid) }
        if ContinuousClock.now - known.read > Self.displayFresh, state.withLock({ $0.refreshing.insert(udid).inserted }) {
            // task-owner: one background read per phone at a time; it ends with devicectl's answer (20 s at most).
            Task { [self] in
                defer { _ = state.withLock { $0.refreshing.remove(udid) } }
                _ = try? await readDisplay(udid)
            }
        }
        return known.size
    }

    private func readDisplay(_ udid: String) async throws -> ScreenSize {
        let result = try await runner.run(["devicectl", "device", "info", "displays", "--device", udid, "--json-output", "-",
                                           "--quiet"], stdin: nil, deadline: .seconds(20))
        guard result.status == 0 else {
            throw PhoneError.commandFailed(command: "devicectl displays", status: result.status, stderr: result.stderr)
        }
        let size = try PhoneRules.reply(ScreenSize.self, "bluetooth_display_points", ["output": PhoneRules.text(result.stdout)],
                                        what: "the iPhone's screen size")
        state.withLock { $0.displays[udid] = (size, .now) }
        return size
    }

    public func send(_ input: PhoneInput, to udid: String) async throws {
        // Opening an app or a page: devicectl first, the keyboard's Spotlight when it is refused
        // (BluetoothIPhoneDriver+Open.swift).
        switch input {
        case .launch(let target):
            return try await open(target: target, url: nil, on: udid)
        case .openURL(let url):
            return try await open(target: nil, url: url, on: udid)
        default:
            break
        }
        guard let phone = await lockdown(udid), await connected(to: phone) else {
            throw PhoneError.driverNotReady(kind: .bluetooth, why: .needsSetup(BluetoothStrings.pair))
        }
        let screen = try await screenPoints(udid)
        // The phone's language picks the keyboard layout text is typed with (a German phone reads the U.S. Z key as y).
        var fields: [String: Any] = phone.keyboardFields
        fields["input"] = input.wire
        fields["screen"] = [screen.x, screen.y]
        if let mode = pointerMode(udid) { fields["pointer"] = mode }
        let plan: Plan
        do {
            plan = try PhoneRules.reply(Plan.self, "bluetooth_hid_plan", fields, what: "the Bluetooth input")
        } catch let refusal as PhoneRules.Refusal where refusal.kind == "outside_screen" {
            throw PhoneError.outsideScreen
        } catch let refusal as PhoneRules.Refusal where input.kind == "text" && refusal.what != nil {
            // The characters no key types, by name: "text is not available" made an agent give up on a story with
            // one curly apostrophe (iphone-use-preview15, 2026-12-18).
            throw PhoneError.untypable(refusal.what ?? "")
        } catch is PhoneRules.Refusal {
            throw PhoneError.unsupported(mode: .device, what: "\(input.kind) (bluetooth driver)")
        }
        // The helper writes the reports and keeps the gesture's timing (a press held, a swipe's path).
        try await write(plan.steps.map { ($0.report, $0.afterMS) }, to: phone)
    }

    /// Has the helper write `steps` (report hex, wait after it) to `phone`'s HID channel (by its Bluetooth address: with
    /// two phones linked, each input reaches the phone it is for); a refusal is the step that fixes it.
    func write(_ steps: [(report: String, afterMS: Int)], to phone: LockdownValues) async throws {
        let steps: [[String: Any]] = steps.map { ["report": $0.report, "after_ms": $0.afterMS] }
        do {
            _ = try await call(["op": "write", "address": phone.bluetoothAddress, "steps": steps])
        } catch let error as BluetoothHostError where error.code == "bluetooth_not_connected" {
            throw PhoneError.driverNotReady(kind: .bluetooth, why: .needsSetup(BluetoothStrings.pair))
        } catch let error as BluetoothHostError {
            throw PhoneError.driverNotReady(kind: .bluetooth, why: Self.readiness(for: error))
        }
    }

    /// The measured pointer mapping for `udid`, as `bluetooth_hid_fit` answered it.
    func pointerMode(_ udid: String) -> Any? {
        state.withLock { $0.pointer[udid] }.flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }

    /// Uses a measured pointer mapping for `udid` (`cmux-phone-core`'s `bluetooth_hid_fit` answer).
    public func setPointer(_ mode: [String: Any], for udid: String) {
        guard let json = try? JSONSerialization.data(withJSONObject: mode) else { return }
        state.withLock { $0.pointer[udid] = json }
    }

    // MARK: -

    /// Publishes the HID record in the helper (once per helper; a later start answers at once).
    private func startLink() async throws {
        let record = try PhoneRules.decode(String.self, "record", "bluetooth_hid_record", ["name": "cmux"],
                                           what: "the Bluetooth HID record")
        _ = try await call(["op": "start", "record": record])
    }

    func lockdown(_ udid: String) async -> LockdownValues? {
        if let known = state.withLock({ $0.phones[udid] }) { return known }
        let values = await readLockdown(udid)
        if let values { state.withLock { $0.phones[udid] = values } }
        return values
    }

    /// Opens the HID channels to `phone` in the helper when they are not open; true once the interrupt channel is open
    /// (the helper waits at most 4 s).
    func connected(to phone: LockdownValues) async -> Bool {
        do {
            return try await call(["op": "connect", "address": phone.bluetoothAddress])["connected"] as? Bool ?? false
        } catch {
            logger.info("HID connect failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    func call(_ request: [String: Any]) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: request)
        let reply = try await host.call(data)
        guard let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            throw PhoneError.unreadable(what: "the Bluetooth helper's answer")
        }
        return object
    }

    private struct ScreenSize: Decodable, Sendable {
        let width: Double
        let height: Double
        /// The lit display's id, when devicectl names one.
        let display: String?
    }

    private struct Plan: Decodable {
        struct Step: Decodable {
            let report: String
            let afterMS: Int
            enum CodingKeys: String, CodingKey {
                case report
                case afterMS = "after_ms"
            }
        }
        let steps: [Step]
    }
}

/// The bluetooth driver's setup sentences (Localizable.xcstrings in this module).
enum BluetoothStrings {
    static var unavailable: String {
        t("phone.bluetooth.unavailable", "This Mac's Bluetooth can't act as a keyboard and pointer for an iPhone.")
    }
    static var connectCable: String {
        t("phone.bluetooth.connectCable", "Plug in your iPhone, unlock it and tap Trust.")
    }
    static var permission: String {
        t("phone.bluetooth.permission", "Allow cmux to use Bluetooth (Settings > iPhone Use).")
    }
    static var macBluetoothOff: String {
        t("phone.bluetooth.macBluetoothOff", "Turn on Bluetooth on this Mac.")
    }
    static var helperOff: String {
        t("phone.bluetooth.helperOff", "Allow cmux to use Bluetooth (Settings > iPhone Use).")
    }
    static var helperOutdated: String {
        t("phone.bluetooth.helperOutdated", "Update cmux to use iPhone Use: the cmux Helper is too old.")
    }
    static var pair: String {
        t("phone.bluetooth.pair", "On your iPhone, open Settings > Bluetooth and tap this Mac, then Pair.")
    }

    private static func t(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, bundle: .localizedModule)
    }
}
