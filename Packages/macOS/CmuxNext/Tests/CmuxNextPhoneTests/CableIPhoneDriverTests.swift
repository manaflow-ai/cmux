import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextPhone

/// Answers the Cable driver's helper requests by op, and records them.
final class FakeCableHelper: CableHelping, Sendable {
    private let state = Mutex<[Data]>([])
    let answers: [String: Data]
    let failure: CableHelperError?

    /// `answers`: each op's answer object (an op without one answers `{"ok":false}`); `failure`: every call throws it.
    init(_ answers: [String: [String: Any]] = [:], failure: CableHelperError? = nil) {
        self.answers = answers.compactMapValues { try? JSONSerialization.data(withJSONObject: $0) }
        self.failure = failure
    }

    var requests: [[String: Any]] {
        state.withLock { $0 }.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    var ops: [String] { requests.compactMap { $0["op"] as? String } }

    func call(_ request: Data, deadline: Duration) async throws -> Data {
        state.withLock { $0.append(request) }
        if let failure { throw failure }
        let op = ((try? JSONSerialization.jsonObject(with: request)) as? [String: Any])?["op"] as? String ?? ""
        return answers[op] ?? Data(#"{"ok":false}"#.utf8)
    }
}

/// A screen that answers at once (no devicectl), and counts its stills.
final class FixedCableScreen: IPhoneCableScreen, Sendable {
    private let shots = Mutex(0)
    var stills: Int { shots.withLock { $0 } }

    func screenshot(_ udid: String, to file: URL) async throws {
        shots.withLock { $0 += 1 }
        FileManager.default.createFile(atPath: file.path, contents: Data("png".utf8))
    }

    func screenPoints(_ udid: String) async throws -> PhonePoint { PhonePoint(x: 430, y: 932) }
    func displayID(_ udid: String) async -> String? { "display-1" }
}

/// The Cable driver's app side (plans/cmux-next/iphone-wired-stream.md): it reaches `cmux-iphone-cable` through
/// ``CableHelping`` and fails soft. Readiness and plans are `cmux-phone-core`'s (cable_tests.rs: edge swipes, the
/// keymap, the ABI mismatch, the choice); here, that every way the helper can be wrong leaves the driver not ready, so
/// Automatic reaches Bluetooth, and that a plan's steps reach the helper as they are.
@Suite struct CableIPhoneDriverTests {
    static let udid = "00008140-001E3C840E8B001C"

    static func driver(_ helper: FakeCableHelper, runner: FakePhoneRunner = FakePhoneRunner()) -> CableIPhoneDriver {
        CableIPhoneDriver(helper: helper, runner: runner, screen: FixedCableScreen(), lockdown: { _ in nil })
    }

    static var loaded: [String: Any] {
        ["ok": true, "protocol": 1, "loaded": true, "core_device": "699.4", "shim_abi": 3, "expected_shim_abi": 3]
    }

    static func isUnavailable(_ readiness: IPhoneDriverReadiness) -> Bool {
        if case .unavailable = readiness { return true }
        return false
    }

    /// The helper loaded a shim of another ABI (or refused it): unavailable, and nothing is sent to the phone. Whether
    /// the rules answer (incompatible) or not (an app FFI from before them), the driver is never ready.
    @Test func anABIMismatchFailsSoft() async {
        let refused = FakeCableHelper(["hello": ["ok": true, "protocol": 1, "loaded": false, "stage": "abi", "shim_abi": 2,
                                                 "expected_shim_abi": 3, "error": "shim ABI 2, helper wants 3"]])
        #expect(Self.isUnavailable(await Self.driver(refused).readiness(Self.udid)))
        #expect(refused.ops == ["hello"], "a helper that did not load is asked nothing else")
        var loadedWrong = Self.loaded
        loadedWrong["shim_abi"] = 2
        let wrong = FakeCableHelper(["hello": loadedWrong, "devices": ["ok": true, "devices": [["udid": Self.udid]]],
                                     "open": ["ok": true]])
        #expect(Self.isUnavailable(await Self.driver(wrong).readiness(Self.udid)))
        #expect(!wrong.ops.contains("run"))
    }

    @Test func noHelperOrADeadOneIsUnavailable() async {
        for failure in [CableHelperError.missing, .ended, .timedOut] {
            #expect(Self.isUnavailable(await Self.driver(FakeCableHelper(failure: failure)).readiness(Self.udid)))
        }
        // A helper whose answers do not read.
        #expect(Self.isUnavailable(await Self.driver(FakeCableHelper(["hello": ["unexpected": true]])).readiness(Self.udid)))
    }

    /// Automatic (no driver named): a Cable driver that is not ready leaves input on Bluetooth.
    @Test func automaticFallsBackToBluetoothWhenCableIsNotReady() async throws {
        let registry = IPhoneDriverRegistry()
        let helper = FakeCableHelper(["hello": ["ok": true, "protocol": 1, "loaded": false, "stage": "abi"]])
        registry.register(Self.driver(helper))
        let bluetooth = FakeIPhoneDriver(.bluetooth)
        registry.register(bluetooth)
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), drivers: registry)
        try await backend.send(.tap(PhonePoint(x: 3, y: 4)), to: PhoneDeviceID(mode: .device, raw: Self.udid))
        #expect(bluetooth.sent == [.tap(PhonePoint(x: 3, y: 4))])
        #expect(!helper.ops.contains("run"))
    }

    /// Automatic with both ready: Cable. The setting names Bluetooth: Bluetooth, though Cable is ready. The setting
    /// names Cable and Cable is not ready: its step, never a silent switch to Bluetooth.
    @Test func theConnectionSettingPicksTheDriver() async throws {
        let phone = PhoneDeviceID(mode: .device, raw: "DEV-1")
        let registry = IPhoneDriverRegistry()
        let cable = FakeIPhoneDriver(.cable)
        let bluetooth = FakeIPhoneDriver(.bluetooth)
        registry.register(cable)
        registry.register(bluetooth)
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), drivers: registry)
        try await backend.send(.tap(PhonePoint(x: 1, y: 1)), to: phone)
        #expect(cable.sent.count == 1 && bluetooth.sent.isEmpty)
        registry.setConnection { .bluetooth }
        try await backend.send(.tap(PhonePoint(x: 2, y: 2)), to: phone)
        #expect(cable.sent.count == 1 && bluetooth.sent.count == 1)

        let notReady = IPhoneDriverRegistry()
        notReady.register(FakeIPhoneDriver(.cable, readiness: .needsSetup("Plug it in.")))
        let fallback = FakeIPhoneDriver(.bluetooth)
        notReady.register(fallback)
        notReady.setConnection { .cable }
        await #expect(throws: PhoneError.self) {
            try await XcodePhoneBackend(runner: FakePhoneRunner(), drivers: notReady).send(.tap(PhonePoint(x: 1, y: 1)), to: phone)
        }
        #expect(fallback.sent.isEmpty)
    }

    /// A plan's steps go to the helper as `cable_plan` wrote them: the bottom-edge swipe keeps its edge on every event.
    @Test func planStepsReachTheHelperAsTheyAre() async throws {
        let helper = FakeCableHelper(["run": ["ok": true, "sent": 3]])
        let json = #"""
        {"steps":[{"touch":{"x":0.5,"y":1.0,"phase":"down","edge":"bottom"},"after_ms":16},
                  {"touch":{"x":0.5,"y":0.7,"phase":"move","edge":"bottom"},"after_ms":16},
                  {"touch":{"x":0.5,"y":0.45,"phase":"up","edge":"bottom"},"after_ms":0},
                  {"key":{"usage":225,"down":true},"after_ms":8},
                  {"button":{"page":12,"usage":64,"down":false},"after_ms":0}]}
        """#
        let plan = try JSONDecoder().decode(CableIPhoneDriver.Plan.self, from: Data(json.utf8))
        try await Self.driver(helper).run(plan.steps, on: Self.udid)
        let run = try #require(helper.requests.first { $0["op"] as? String == "run" })
        #expect(run["udid"] as? String == Self.udid)
        let steps = try #require(run["steps"] as? [[String: Any]])
        #expect(steps.count == 5)
        let edges = steps.prefix(3).compactMap { ($0["touch"] as? [String: Any])?["edge"] as? String }
        #expect(edges == ["bottom", "bottom", "bottom"])
        #expect((steps[3]["key"] as? [String: Any])?["usage"] as? Int == 0xE1)
        #expect((steps[4]["button"] as? [String: Any])?["usage"] as? Int == 0x40)
        #expect(steps[0]["after_ms"] as? Int == 16)
        #expect(steps[3]["touch"] == nil, "a key step carries no touch")
    }

    /// A paste puts the text on the phone's pasteboard once, presses Command-V through the helper, and never restores the
    /// old text: iOS's "Allow Paste" question can hold the paste until the agent taps Allow, after any restore, and the
    /// old text was pasted instead. One devicectl call, no read of the old pasteboard, no second copy.
    @Test func aPasteLeavesThePastedTextOnThePhonesPasteboard() async throws {
        let helper = FakeCableHelper(["run": ["ok": true, "sent": 4]])
        let runner = FakePhoneRunner()
        runner.answer(["devicectl", "device", "pasteboard", "paste"], PhoneCommandResult(status: 0, stdout: Data("old".utf8)))
        let commandV = [(227, true), (25, true), (25, false), (227, false)].map {
            CableIPhoneDriver.Plan.Step(key: .init(usage: $0.0, down: $0.1), afterMS: 8)
        }
        try await Self.driver(helper, runner: runner).paste("ok 👍", then: commandV, on: Self.udid)
        let pasteboard = runner.runs.filter { $0.contains("pasteboard") }
        #expect(pasteboard == [["devicectl", "device", "pasteboard", "copy", "--device", Self.udid, "--quiet"]])
        #expect(runner.stdins == [Data("ok 👍".utf8)])
        #expect(helper.ops == ["run"])
        let steps = try #require(helper.requests.first?["steps"] as? [[String: Any]])
        #expect(steps.count == 4)
    }

    @Test func aFailedPasteboardCopyPressesNothing() async throws {
        let helper = FakeCableHelper(["run": ["ok": true]])
        let runner = FakePhoneRunner()
        runner.answer(["devicectl", "device", "pasteboard", "copy"], PhoneCommandResult(status: 1, stderr: "no tunnel"))
        let step = CableIPhoneDriver.Plan.Step(key: .init(usage: 25, down: true), afterMS: 0)
        await #expect(throws: PhoneError.self) {
            try await Self.driver(helper, runner: runner).paste("ok 👍", then: [step], on: Self.udid)
        }
        #expect(helper.ops.isEmpty)
    }

    @Test func aFailedRunSaysToReconnect() async throws {
        let helper = FakeCableHelper(["run": ["ok": false, "step": 0, "error": "tunnel closed"]])
        let step = CableIPhoneDriver.Plan.Step(key: .init(usage: 4, down: true), afterMS: 0)
        await #expect(throws: PhoneError.self) { try await Self.driver(helper).run([step], on: Self.udid) }
    }

    /// Stills come through the helper's open session; anything it can't (an older helper, a dropped session, no file
    /// written) takes the still from the fallback (devicectl's), so a screenshot never fails because of the helper.
    @Test func screenshotsUseTheSessionThenTheFallback() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cable-screen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // The helper wrote the still: the fallback takes none.
        let written = dir.appendingPathComponent("session.png")
        FileManager.default.createFile(atPath: written.path, contents: Data("png".utf8))
        let helper = FakeCableHelper(["screenshot": ["ok": true, "ms": 180]])
        let fallback = FixedCableScreen()
        try await CableSessionScreen(helper: helper, fallback: fallback).screenshot(Self.udid, to: written)
        #expect(helper.requests.first?["path"] as? String == written.path)
        #expect(helper.requests.first?["display"] as? String == "display-1", "the lit display, as the fallback names it")
        #expect(fallback.stills == 0)

        // An older helper (unknown op), a capture that failed, an answer with no file, or no helper: the fallback's.
        let helpers = [FakeCableHelper(["screenshot": ["ok": false, "error": "unknown_op"]]),
                       FakeCableHelper(["screenshot": ["ok": false, "error": "tunnel closed"]]),
                       FakeCableHelper(["screenshot": ["ok": true]]), FakeCableHelper(failure: .missing)]
        for helper in helpers {
            let file = dir.appendingPathComponent("\(UUID().uuidString).png")
            let fallback = FixedCableScreen()
            try await CableSessionScreen(helper: helper, fallback: fallback).screenshot(Self.udid, to: file)
            #expect(fallback.stills == 1)
            #expect(FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test func eachStepIsOneSentence() {
        for step in [CableStrings.xcode, CableStrings.connect, CableStrings.helperMissing, CableStrings.incompatible,
                     CableStrings.failed] {
            #expect(!step.contains("\n") && step.count <= 120, "\(step)")
        }
        #expect(CableIPhoneDriver.readiness(nil) == .unavailable(CableStrings.failed))
        #expect(CableIPhoneDriver.readiness(.unavailable(.incompatible)) == .unavailable(CableStrings.incompatible))
        #expect(CableIPhoneDriver.readiness(.needsSetup(.trust)) == .needsSetup(BluetoothStrings.connectCable))
        #expect(CableIPhoneDriver.readiness(.ready) == .ready)
    }
}
