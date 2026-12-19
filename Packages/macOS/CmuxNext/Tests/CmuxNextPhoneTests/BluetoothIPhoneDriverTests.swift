import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextPhone

/// The bluetooth real-iPhone driver's app side (plans/cmux-next/iphone-use.md): everything that needs a system grant
/// (the HID link, the capture device) goes to the Computer Use helper through ``BluetoothHosting``, and the helper's
/// refusals become one setup step. The report bytes, the plans and the display parsing are tested in
/// `cmux-phone-core` (bluetooth_hid_tests.rs); the helper's side in CmuxRemote's IPhoneBluetoothTests.
@Suite struct BluetoothIPhoneDriverTests {
    static let wired = LockdownValues(bluetoothAddress: "AA:BB:CC:DD:EE:FF", deviceName: "iPhone")

    static func driver(_ host: FakeBluetoothHost, runner: FakePhoneRunner = FakePhoneRunner(),
                       wired: LockdownValues? = BluetoothIPhoneDriverTests.wired) -> BluetoothIPhoneDriver {
        BluetoothIPhoneDriver(host: host, runner: runner, lockdown: { _ in wired })
    }

    @Test func aWiredPairedPhoneIsReadyThroughTheHelper() async throws {
        let host = FakeBluetoothHost(connected: true)
        #expect(await Self.driver(host).readiness("UDID") == .ready)
        let requests = host.requests
        try #require(requests.map { $0["op"] as? String } == ["start", "connect"])
        // The record is cmux-phone-core's, as hex; the helper publishes it.
        #expect((requests[0]["record"] as? String)?.isEmpty == false)
        #expect(requests[1]["address"] as? String == "AA:BB:CC:DD:EE:FF")
    }

    /// Two phones linked to this Mac: each write names its phone, so an input never reaches the other one.
    @Test func aWriteNamesItsPhone() async throws {
        let host = FakeBluetoothHost(connected: true)
        let phone = LockdownValues(bluetoothAddress: "14:35:B7:C4:C6:C0", deviceName: "iPhone", developerMode: true)
        try await Self.driver(host).write([(report: "a1020000", afterMS: 0)], to: phone)
        let write = try #require(host.requests.first { $0["op"] as? String == "write" })
        #expect(write["address"] as? String == "14:35:B7:C4:C6:C0")
    }

    @Test func eachMissingStepIsOneSentence() async {
        #expect(await Self.driver(FakeBluetoothHost(connected: false)).readiness("UDID") == .needsSetup(BluetoothStrings.pair))
        #expect(await Self.driver(FakeBluetoothHost(connected: true), wired: nil).readiness("UDID") == .needsSetup(BluetoothStrings.connectCable))
        let permission = BluetoothHostError(code: "permission", message: "Bluetooth permission is not granted to the cmux Helper")
        #expect(await Self.driver(FakeBluetoothHost(refusal: permission)).readiness("UDID") == .needsSetup(BluetoothStrings.permission))
        let off = BluetoothHostError.parse("this cmux has no cmux Remote (the daemon does not run it)")
        #expect(off.code == BluetoothHostError.unavailable)
        #expect(await Self.driver(FakeBluetoothHost(refusal: off)).readiness("UDID") == .unavailable(BluetoothStrings.helperOff))
        let noRadio = BluetoothHostError.parse("remote host refused: bluetooth_unavailable: this Mac's Bluetooth cannot act as a keyboard")
        #expect(noRadio.code == "bluetooth_unavailable")
        #expect(await Self.driver(FakeBluetoothHost(refusal: noRadio)).readiness("UDID") == .unavailable(BluetoothStrings.unavailable))
        // A helper from an older cmux (a DEV build running the installed NIGHTLY's): the daemon refuses at once with
        // this text (computer_use_host/iphone.rs, inside its remote_host_unavailable refusal), and the step says to update.
        let outdated = BluetoothHostError.parse("remote_host_unavailable: helper_outdated: the Computer Use helper this cmux runs is "
                                                + "from an older cmux and does not serve iphone-bluetooth; update cmux")
        #expect(outdated.code == BluetoothHostError.outdated)
        #expect(await Self.driver(FakeBluetoothHost(refusal: outdated)).readiness("UDID") == .unavailable(BluetoothStrings.helperOutdated))
        // As the app's daemon call throws it (DaemonError.command, 2026-12-12 iphone-use-preview5, whose helper the
        // daemon did not stage): its "failed: " is the call's, not the helper's `failed`, so the step is the helper's,
        // never "this Mac's Bluetooth can't act as a keyboard".
        let notStarted = BluetoothHostError.parse("remote-host-call failed: unavailable: cmux couldn't start Computer Use. "
                                                  + "Restart cmux. [remote_host_unavailable]")
        #expect(notStarted.code == BluetoothHostError.unavailable)
        #expect(await Self.driver(FakeBluetoothHost(refusal: notStarted)).readiness("UDID") == .unavailable(BluetoothStrings.helperOff))
        let wrappedOutdated = BluetoothHostError.parse("remote-host-call failed: helper_outdated: the Computer Use helper this cmux "
                                                       + "runs is from an older cmux [remote_host_unavailable]")
        #expect(wrappedOutdated.code == BluetoothHostError.outdated)
        #expect(!wrappedOutdated.message.contains("[remote_host_unavailable]"))
        let helperFailed = BluetoothHostError.parse("remote-host-call failed: failed: bluetoothd refused the HID record [remote_host_unavailable]")
        #expect(helperFailed == BluetoothHostError(code: "failed", message: "bluetoothd refused the HID record"))
        for step in [BluetoothStrings.pair, BluetoothStrings.connectCable, BluetoothStrings.permission, BluetoothStrings.helperOff,
                     BluetoothStrings.unavailable, BluetoothStrings.helperOutdated] {
            #expect(!step.contains("\n") && step.count <= 120, "\(step)")
        }
    }

    @Test func aScreenshotComesFromTheHelpersCaptureDevice() async throws {
        let host = FakeBluetoothHost(connected: true)
        let runner = FakePhoneRunner()
        try await Self.driver(host, runner: runner).screenshot("UDID", to: URL(fileURLWithPath: "/tmp/shot.png"))
        let capture = try #require(host.requests.last)
        #expect(capture["op"] as? String == "capture")
        #expect(capture["device_name"] as? String == "iPhone")
        #expect(capture["path"] as? String == "/tmp/shot.png")
        #expect(runner.runs.isEmpty, "no devicectl when the capture device answers")
    }

    @Test func aRefusedCaptureFallsBackToDevicectl() async {
        let host = FakeBluetoothHost(connected: true, refuseCapture: true)
        let runner = FakePhoneRunner()
        runner.answer(["devicectl", "device", "info", "displays"], PhoneCommandResult(status: 1, stderr: "locked"))
        await #expect(throws: PhoneError.self) {
            try await Self.driver(host, runner: runner).screenshot("UDID", to: URL(fileURLWithPath: "/tmp/shot.png"))
        }
        #expect(runner.runs.contains { $0.starts(with: ["devicectl", "device", "info", "displays"]) })
    }

    @Test func inputWithNoLinkAsksToPair() async {
        let driver = Self.driver(FakeBluetoothHost(connected: false))
        await #expect(throws: PhoneError.driverNotReady(kind: .bluetooth, why: .needsSetup(BluetoothStrings.pair))) {
            try await driver.send(.text("hi"), to: "UDID")
        }
    }

    /// An agent's story with a curly apostrophe was refused as "text is not available" and it gave up
    /// (iphone-use-preview15, 2026-12-18): curly punctuation types, and only characters no key types are refused, by name.
    @Test func textTypesCurlyPunctuationAndNamesWhatNoKeyTypes() async throws {
        let runner = FakePhoneRunner()
        runner.answer(["devicectl", "device", "info", "displays"],
                      PhoneCommandResult(status: 0, stdout: Data(BluetoothIPhoneDriverOpenTests.displays.utf8)))
        let host = FakeBluetoothHost(connected: true)
        let driver = Self.driver(host, runner: runner)
        try await driver.send(.text("It\u{2019}s late \u{2014} caf\u{00E9}"), to: "UDID")
        #expect(host.requests.contains { $0["op"] as? String == "write" })
        do {
            try await driver.send(.text("hi \u{1F642}"), to: "UDID")
            Issue.record("an emoji was typed")
        } catch let error as PhoneError {
            guard case .untypable(let why) = error else { Issue.record("\(error)"); return }
            #expect(why.contains("\u{1F642}"), "\(why)")
            #expect(PhoneErrorCopy.sentence(error) == PhoneStrings.errorUnsupported)
        }
    }

    /// A phone set to German read the U.S. keys' z as y (iOS reads the keyboard with the language's hardware layout): the
    /// plan requests carry the phone's language and locale, which pick the layout in cmux-phone-core
    /// (keyboard_layout.rs; bluetooth_launch_tests.rs the_plan_types_with_the_phone_language); a phone that says neither sends none.
    @Test func plansCarryThePhonesLanguage() {
        let german = LockdownValues(bluetoothAddress: "AA:BB:CC:DD:EE:FF", deviceName: "iPhone", language: "de-DE", locale: "de_DE")
        #expect(german.keyboardFields as? [String: String] == ["language": "de-DE", "locale": "de_DE"])
        #expect(Self.wired.keyboardFields.isEmpty)
    }

    /// The driver sends a German phone's text with its language fields; the plan still answers and the helper writes.
    /// Like the other sends here, needs the pinned FFI to carry `bluetooth_display_points`.
    @Test func aGermanPhonesTextIsWritten() async throws {
        let german = LockdownValues(bluetoothAddress: "AA:BB:CC:DD:EE:FF", deviceName: "iPhone", language: "de-DE", locale: "de_DE")
        let runner = FakePhoneRunner()
        runner.answer(["devicectl", "device", "info", "displays"],
                      PhoneCommandResult(status: 0, stdout: Data(BluetoothIPhoneDriverOpenTests.displays.utf8)))
        let host = FakeBluetoothHost(connected: true)
        try await Self.driver(host, runner: runner, wired: german).send(.text("Hallo"), to: "UDID")
        #expect(host.requests.contains { $0["op"] as? String == "write" })
    }

    /// Each gesture from the phone pane read the screen size over the cable first (devicectl, about 1.7 s), so taps and
    /// swipes landed late (2026-12-18): a fresh read is reused.
    @Test func gesturesReuseAFreshScreenSize() async throws {
        let runner = FakePhoneRunner()
        runner.answer(["devicectl", "device", "info", "displays"],
                      PhoneCommandResult(status: 0, stdout: Data(BluetoothIPhoneDriverOpenTests.displays.utf8)))
        let driver = Self.driver(FakeBluetoothHost(connected: true), runner: runner)
        try await driver.send(.tap(PhonePoint(x: 10, y: 10)), to: "UDID")
        try await driver.send(.tap(PhonePoint(x: 20, y: 20)), to: "UDID")
        #expect(try await driver.screenPoints("UDID") == PhonePoint(x: 430, y: 932))
        #expect(runner.runs.filter { $0.starts(with: ["devicectl", "device", "info", "displays"]) }.count == 1)
    }

    @Test func aFailedDisplayReadIsACommandFailure() async {
        let runner = FakePhoneRunner()
        runner.answer(["devicectl", "device", "info", "displays"], PhoneCommandResult(status: 1, stderr: "locked"))
        let driver = Self.driver(FakeBluetoothHost(connected: true), runner: runner)
        await #expect(throws: PhoneError.self) { try await driver.screenPoints("UDID") }
    }
}

/// The Computer Use helper's Bluetooth side, as the driver sees it.
final class FakeBluetoothHost: BluetoothHosting, Sendable {
    private let state = Mutex<[Data]>([])
    let connected: Bool
    let refusal: BluetoothHostError?
    let refuseCapture: Bool
    init(connected: Bool = true, refusal: BluetoothHostError? = nil, refuseCapture: Bool = false) {
        self.connected = connected
        self.refusal = refusal
        self.refuseCapture = refuseCapture
    }

    var requests: [[String: Any]] {
        state.withLock { $0 }.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func call(_ request: Data) async throws -> Data {
        state.withLock { $0.append(request) }
        if let refusal { throw refusal }
        let fields = try JSONSerialization.jsonObject(with: request) as? [String: Any] ?? [:]
        let answer: [String: Any]
        switch fields["op"] as? String {
        case "start": answer = ["started": true]
        case "connect": answer = ["connected": connected]
        case "capture":
            if refuseCapture { throw BluetoothHostError(code: "capture_no_frame", message: "no frame") }
            answer = ["path": fields["path"] ?? ""]
        case "write":
            if !connected { throw BluetoothHostError(code: "bluetooth_not_connected", message: "no channel") }
            answer = ["written": (fields["steps"] as? [Any])?.count ?? 0]
        default: throw BluetoothHostError(code: "bad_request", message: "unknown op")
        }
        return try JSONSerialization.data(withJSONObject: answer)
    }
}
