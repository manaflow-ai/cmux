import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextPhone

@Suite struct XcodePhoneBackendTests {
    let sim = PhoneDeviceID(mode: .simulator, raw: "SIM-1")
    let dev = PhoneDeviceID(mode: .device, raw: "DEV-1")

    @Test func listsSimulatorsAndRealDevicesTogether() async throws {
        let runner = FakePhoneRunner()
        runner.answer(["simctl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("simctl-list")))
        runner.answer(["devicectl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("devicectl-list")))
        let phones = try await XcodePhoneBackend(runner: runner).devices()
        #expect(phones.filter { $0.mode == .simulator }.count == 5)
        #expect(phones.filter { $0.mode == .device }.count == 2)
    }

    /// Every phone list asks each wired phone's driver how ready it is. Asked one after the other, two wired phones
    /// behind a helper that never answered held `phone list` and `phone status` 20 s each, past their deadlines
    /// (iphone-use-preview2, 2026-12-12): each phone is asked at once, so the list waits for the slowest answer.
    @Test(.timeLimit(.minutes(1))) func everyWiredPhonesDriverIsAskedAtOnce() async throws {
        let runner = FakePhoneRunner()
        runner.answer(["simctl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("simctl-list")))
        runner.answer(["devicectl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("devicectl-list")))
        let drivers = IPhoneDriverRegistry()
        // Answers no phone until both wired phones have been asked: one at a time never finishes.
        drivers.register(BarrierDriver(phones: 2))
        let phones = try await XcodePhoneBackend(runner: runner, drivers: drivers).devices()
        let wired = phones.filter { $0.mode == .device }
        try #require(wired.count == 2)
        for phone in wired { #expect(drivers.hasReadyDriver(phone.id.raw), "\(phone.id)") }
    }

    /// `xcode-select` naming the Command Line Tools made `xcrun simctl` fail, so the phone tab said "No phones"
    /// beside a booted simulator (2026-12-09): the Xcode the app found reaches every command and the log line.
    @Test func theChosenXcodeReachesSimctl() async throws {
        let xcode = "/Applications/Xcode.app/Contents/Developer"
        let log = try await XcodePhoneBackend(runner: FakePhoneRunner(), developerDirectory: xcode).logCommand(sim)
        #expect(log.prefix(3) == ["/usr/bin/env", "DEVELOPER_DIR=\(xcode)", "/usr/bin/xcrun"])
        #expect(try await XcodePhoneBackend(runner: FakePhoneRunner()).logCommand(sim).first == "/usr/bin/xcrun")
        let echo = PhoneProcessRunner(launcher: nil, developerDirectory: xcode)
        let seen = try await echo.run(["/bin/sh", "-c", "printf %s \"$DEVELOPER_DIR\""], stdin: nil, deadline: .seconds(20))
        #expect(String(decoding: seen.stdout, as: UTF8.self) == xcode)
    }

    @Test func aMacWithoutDevicectlStillListsSimulators() async throws {
        let runner = FakePhoneRunner()
        runner.answer(["simctl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("simctl-list")))
        runner.answer(["devicectl"], PhoneCommandResult(status: 72, stderr: "unable to find utility"))
        #expect(try await XcodePhoneBackend(runner: runner).devices().count == 5)
    }

    @Test func screenshotUsesSimctlForSimulatorsAndDevicectlForDevices() async throws {
        let runner = FakePhoneRunner()
        let backend = XcodePhoneBackend(runner: runner)
        try await backend.screenshot(sim, to: URL(fileURLWithPath: "/tmp/a.png"))
        try await backend.screenshot(dev, to: URL(fileURLWithPath: "/tmp/b.png"))
        #expect(runner.runs == [
            ["simctl", "io", "SIM-1", "screenshot", "--type=png", "/tmp/a.png"],
            ["devicectl", "device", "capture", "screenshot", "--device", "DEV-1", "--destination", "/tmp/b.png", "--quiet"],
        ])
    }

    @Test func recordingIsH264MovOnSimulatorAndMp4OnDevice() async throws {
        let runner = FakePhoneRunner()
        let backend = XcodePhoneBackend(runner: runner)
        _ = try await backend.startVideo(sim, to: URL(fileURLWithPath: "/tmp/s.mov"))
        _ = try await backend.startVideo(dev, to: URL(fileURLWithPath: "/tmp/d.mp4"))
        #expect(runner.started.map(\.arguments) == [
            ["simctl", "io", "SIM-1", "recordVideo", "--codec=h264", "--force", "/tmp/s.mov"],
            ["devicectl", "device", "capture", "screen-record", "--device", "DEV-1", "--destination", "/tmp/d.mp4", "--codec", "h264", "--quiet"],
        ])
    }

    @Test func bootingABootedSimulatorSucceeds() async throws {
        let runner = FakePhoneRunner()
        runner.answer(["simctl", "boot"], PhoneCommandResult(status: 149, stderr: "Unable to boot device in current state: Booted"))
        try await XcodePhoneBackend(runner: runner).boot(sim)
    }

    /// A boot returns once the phone has finished starting (`bootstatus`), so the live screen watched after it
    /// is not stuck on the boot logo; a phone another tab is booting waits the same way instead of failing.
    @Test func aBootWaitsUntilThePhoneHasStarted() async throws {
        let runner = FakePhoneRunner()
        runner.answer(["simctl", "boot"], PhoneCommandResult(status: 149, stderr: "Unable to boot device in current state: Booting"))
        try await XcodePhoneBackend(runner: runner).boot(sim)
        #expect(runner.runs.contains(["simctl", "bootstatus", sim.raw]))
    }

    @Test func aFailedCommandCarriesItsStderr() async throws {
        let runner = FakePhoneRunner()
        runner.answer(["simctl", "io"], PhoneCommandResult(status: 164, stderr: "Invalid device: SIM-1\n"))
        await #expect(throws: PhoneError.commandFailed(command: "simctl screenshot", status: 164, stderr: "Invalid device: SIM-1\n")) {
            try await XcodePhoneBackend(runner: runner).screenshot(sim, to: URL(fileURLWithPath: "/tmp/x.png"))
        }
    }

    @Test func clipboardTextGoesThroughStdinAndURLsOpen() async throws {
        let runner = FakePhoneRunner()
        let backend = XcodePhoneBackend(runner: runner)
        try await backend.send(.pasteboard("hello"), to: sim)
        try await backend.send(.openURL(URL(string: "https://cmux.com")!), to: sim)
        #expect(runner.runs == [["simctl", "pbcopy", "SIM-1"], ["simctl", "openurl", "SIM-1", "https://cmux.com"]])
        #expect(runner.stdins == [Data("hello".utf8)])
    }

    @Test func realDevicesRefuseInputAndBootWithAClearReason() async {
        let backend = XcodePhoneBackend(runner: FakePhoneRunner())
        // No real-phone driver is registered here: input names no setup step (IPhoneDeviceDriver.swift).
        await #expect(throws: PhoneError.unsupported(mode: .device, what: "input")) {
            try await backend.send(.tap(PhonePoint(x: 1, y: 2)), to: dev)
        }
        await #expect(throws: PhoneError.unsupported(mode: .device, what: "boot")) { try await backend.boot(dev) }
    }
}

/// A Bluetooth driver whose readiness answers once `phones` different phones are waiting for it.
private final class BarrierDriver: IPhoneDeviceDriver {
    let kind = IPhoneDriverKind.bluetooth
    private let phones: Int
    private let waiting = Mutex<(asked: Set<String>, waiters: [CheckedContinuation<Void, Never>])>(([], []))
    init(phones: Int) { self.phones = phones }

    func readiness(_ udid: String) async -> IPhoneDriverReadiness {
        await withCheckedContinuation { waiter in
            let release = waiting.withLock { state -> [CheckedContinuation<Void, Never>] in
                state.asked.insert(udid)
                state.waiters.append(waiter)
                guard state.asked.count >= phones else { return [] }
                defer { state.waiters.removeAll() }
                return state.waiters
            }
            for waiter in release { waiter.resume() }
        }
        return .ready
    }

    func screenshot(_ udid: String, to file: URL) async throws {}
    func screenPoints(_ udid: String) async throws -> PhonePoint { PhonePoint(x: 402, y: 874) }
    func send(_ input: PhoneInput, to udid: String) async throws {}
}
