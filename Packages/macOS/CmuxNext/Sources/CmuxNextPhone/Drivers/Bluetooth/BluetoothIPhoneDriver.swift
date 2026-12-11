import CmuxNextCompat
public import Foundation
import os

private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "phone.bluetooth")

/// The `bluetooth` real-iPhone driver (plans/cmux-next/iphone-use.md): no Developer Mode and nothing installed on the
/// phone. Input: the Mac presents itself to the phone as a Bluetooth keyboard and pointer (``ClassicHIDDevice``) over
/// the Bluetooth pairing the Mac and the phone already share, and reconnects on its own (no prompt on the phone).
/// The keyboard works at once; the pointer drives the touch screen once AssistiveTouch is on. Screen: the phone's
/// capture device over USB (``IPhoneScreenCapture``), else `devicectl`'s screenshot. Which reports perform an input
/// is `cmux-phone-core`'s `bluetooth_hid` plan; this type only moves bytes.
///
/// The keyboard and pointer layout is the one iOS caches per Mac (see `cmux-phone-core` bluetooth_hid::REPORT_MAP);
/// a tap is an absolute pointer press, Home is the swipe up from the bottom edge.
///
/// Process: the Bluetooth and Camera grants belong to the process this runs in. It is built to move into the
/// Computer Use helper unchanged (plans/cmux-next/iphone-use.md, "bluetooth driver: the helper hook"); hosted in the
/// app it asks for those grants itself.
public final class BluetoothIPhoneDriver: IPhoneDeviceDriver, Sendable {
    public let kind = IPhoneDriverKind.bluetooth
    private let runner: any PhoneCommandRunning
    private let link: ClassicHIDDevice
    private let capture = IPhoneScreenCapture()
    private struct State {
        var started: Task<Void, Error>?
        var phones: [String: LockdownValues] = [:]
        /// Measured pointer mappings per phone, as the JSON `bluetooth_hid_fit` answered.
        var pointer: [String: Data] = [:]
    }

    private let state = Mutex(State())

    public init(runner: any PhoneCommandRunning) {
        self.runner = runner
        link = ClassicHIDDevice()
    }

    public func readiness(_ udid: String) async -> IPhoneDriverReadiness {
        do {
            try await startLink()
        } catch ClassicHIDDevice.Failure.unavailable {
            return .unavailable(BluetoothStrings.unavailable)
        } catch {
            logger.error("HID link did not start: \(String(describing: error), privacy: .public)")
            return .unavailable(BluetoothStrings.unavailable)
        }
        guard let phone = await lockdown(udid) else { return .needsSetup(BluetoothStrings.connectCable) }
        if await connected(to: phone) { return .ready }
        return .needsSetup(BluetoothStrings.pair)
    }

    public func screenshot(_ udid: String, to file: URL) async throws {
        if let phone = await lockdown(udid) {
            do {
                try await capture.start(udid: udid, deviceName: phone.deviceName)
                try await capture.screenshot(udid: udid, to: file, wait: 3)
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
        let result = try await runner.run(["devicectl", "device", "info", "displays", "--device", udid, "--json-output", "-",
                                           "--quiet"], stdin: nil, deadline: .seconds(20))
        guard result.status == 0 else {
            throw PhoneError.commandFailed(command: "devicectl displays", status: result.status, stderr: result.stderr)
        }
        return try PhoneRules.reply(ScreenSize.self, "bluetooth_display_points", ["output": PhoneRules.text(result.stdout)],
                                    what: "the iPhone's screen size")
    }

    public func send(_ input: PhoneInput, to udid: String) async throws {
        guard let phone = await lockdown(udid), await connected(to: phone) else {
            throw PhoneError.driverNotReady(kind: .bluetooth, why: .needsSetup(BluetoothStrings.pair))
        }
        let screen = try await screenPoints(udid)
        var fields: [String: Any] = ["input": input.wire, "screen": [screen.x, screen.y]]
        if let json = state.withLock({ $0.pointer[udid] }), let mode = try? JSONSerialization.jsonObject(with: json) {
            fields["pointer"] = mode
        }
        let plan: Plan
        do {
            plan = try PhoneRules.reply(Plan.self, "bluetooth_hid_plan", fields, what: "the Bluetooth input")
        } catch let refusal as PhoneRules.Refusal where refusal.kind == "outside_screen" {
            throw PhoneError.outsideScreen
        } catch is PhoneRules.Refusal {
            throw PhoneError.unsupported(mode: .device, what: "\(input.kind) (bluetooth driver)")
        }
        for step in plan.steps {
            try link.write(step.bytes)
            // wakeup-allow: the gap between two reports of one gesture (a press held, a swipe's path); it runs only
            // while an input is being sent and is the gesture's timing, not a wait for an event.
            if step.afterMS > 0 { try await Task.sleep(for: .milliseconds(step.afterMS)) }
        }
    }

    /// Uses a measured pointer mapping for `udid` (`cmux-phone-core`'s `bluetooth_hid_fit` answer).
    public func setPointer(_ mode: [String: Any], for udid: String) {
        guard let json = try? JSONSerialization.data(withJSONObject: mode) else { return }
        state.withLock { $0.pointer[udid] = json }
    }

    // MARK: -

    private func startLink() async throws {
        let task = state.withLock { state -> Task<Void, Error> in
            if let started = state.started { return started }
            let link = link
            let task = Task {
                let record = try PhoneRules.decode(String.self, "record", "bluetooth_hid_record", ["name": "cmux"],
                                                   what: "the Bluetooth HID record")
                try await link.start(record: Data(hex: record))
            }
            state.started = task
            return task
        }
        do {
            try await task.value
        } catch {
            state.withLock { $0.started = nil }
            throw error
        }
    }

    private func lockdown(_ udid: String) async -> LockdownValues? {
        if let known = state.withLock({ $0.phones[udid] }) { return known }
        let values = await Task.detached(priority: .userInitiated) { LockdownValues.read(udid: udid) }.value
        if let values { state.withLock { $0.phones[udid] = values } }
        return values
    }

    /// Connects the HID channels to `phone` when they are not open; true once the interrupt channel is open.
    private func connected(to phone: LockdownValues) async -> Bool {
        if link.isConnected { return true }
        link.connect(address: phone.bluetoothAddress)
        // wakeup-allow: a bounded wait (4 s) while one command is in flight: the phone accepts the HID channels about
        // a second after the connect; the link's state is read again every 100 ms and the wait ends either way.
        for _ in 0..<40 {
            // wakeup-allow: see above; bounded to 40 reads.
            try? await Task.sleep(for: .milliseconds(100))
            if link.isConnected { return true }
        }
        return false
    }

    private struct ScreenSize: Decodable {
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
            var bytes: [UInt8] { [UInt8](Data(hex: report)) }
        }
        let steps: [Step]
    }
}

extension Data {
    /// Bytes from lowercase or uppercase hex (an odd trailing digit is dropped).
    init(hex: String) {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.utf8.count / 2)
        var high: UInt8?
        for character in hex.utf8 {
            let value: UInt8
            switch character {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): value = character - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): value = character - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): value = character - UInt8(ascii: "A") + 10
            default: continue
            }
            if let first = high {
                bytes.append(first << 4 | value)
                high = nil
            } else {
                high = value
            }
        }
        self.init(bytes)
    }
}

/// The bluetooth driver's setup sentences (Localizable.xcstrings in this module).
enum BluetoothStrings {
    static var unavailable: String {
        t("phone.bluetooth.unavailable", "This Mac's Bluetooth can't act as a keyboard and pointer for an iPhone.")
    }
    static var connectCable: String {
        t("phone.bluetooth.connectCable", "Connect this iPhone to the Mac with a cable and unlock it.")
    }
    static var pair: String {
        t("phone.bluetooth.pair", "Turn on Bluetooth on the iPhone and the Mac, and pair them in the iPhone's Bluetooth settings.")
    }

    private static func t(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, bundle: .localizedModule)
    }
}
