import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextPhone

/// The measured iPhone Mirroring 2.0 window (2026-12-10, macOS 27): 353 x 778 points, the phone's screen
/// opaque at (8, 38) 337 x 732, a 440 x 956 point phone.
private let window = PhonePoint(x: 353, y: 778)
/// The same size, for code inside a type with its own `window(...)` member, which hides the file's `window`.
private let windowSize = window
private let screen = PhoneRect(x: 8, y: 38, width: 337, height: 732)
private let phone = PhonePoint(x: 440, y: 956)

@Suite struct MirroringGeometryTests {
    @Test func deviceCornersAndCenterMapOntoTheMirroredScreen() throws {
        let geometry = MirroringGeometry.of(window: window, opaque: screen, known: phone)
        #expect(geometry.device == phone)
        #expect(try geometry.windowPoint(PhonePoint(x: 0, y: 0)) == PhonePoint(x: 8, y: 38))
        #expect(try geometry.windowPoint(phone) == PhonePoint(x: 345, y: 770))
        let center = try geometry.windowPoint(PhonePoint(x: 220, y: 478))
        #expect(abs(center.x - 176.5) < 0.001 && abs(center.y - 404) < 0.001)
    }

    @Test func aWindowPointReadsBackAsTheSameDevicePoint() throws {
        let geometry = MirroringGeometry.of(window: window, opaque: screen, known: phone)
        for point in [PhonePoint(x: 10, y: 20), PhonePoint(x: 300, y: 900), PhonePoint(x: 440, y: 956)] {
            let back = try #require(geometry.devicePoint(try geometry.windowPoint(point)))
            #expect(abs(back.x - point.x) < 0.0001 && abs(back.y - point.y) < 0.0001)
        }
        #expect(geometry.devicePoint(PhonePoint(x: 2, y: 100)) == nil) // the transparent margin
        #expect(geometry.devicePoint(PhonePoint(x: 100, y: 20)) == nil) // the hidden title bar
    }

    @Test func aPointOffTheScreenIsRefused() {
        let geometry = MirroringGeometry.of(window: window, opaque: screen, known: phone)
        #expect(throws: PhoneError.outsideScreen) { try geometry.windowPoint(PhonePoint(x: -1, y: 10)) }
        #expect(throws: PhoneError.outsideScreen) { try geometry.windowPoint(PhonePoint(x: 10, y: 957)) }
    }

    @Test func aLargerWindowScalesTheSameDevicePoints() throws {
        // View > Larger: the window and its screen grow together; device points stay the phone's.
        let big = MirroringGeometry.of(window: PhonePoint(x: 513, y: 1126),
                                       opaque: PhoneRect(x: 8, y: 38, width: 497, height: 1080), known: phone)
        #expect(big.device == phone)
        let center = try big.windowPoint(PhonePoint(x: 220, y: 478))
        #expect(abs(center.x - 256.5) < 0.001 && abs(center.y - 578) < 0.001)
    }

    @Test func withNoTransparencyTheDefaultInsetsStandIn() {
        // A capture with no transparent margin (or none yet) says nothing about where the screen is.
        let whole = MirroringGeometry.of(window: window, opaque: PhoneRect(x: 0, y: 0, width: 353, height: 778), known: phone)
        #expect(whole.content == screen)
        #expect(MirroringGeometry.of(window: window, opaque: nil, known: phone).content == screen)
        let outside = MirroringGeometry.of(window: window, opaque: PhoneRect(x: 8, y: 38, width: 400, height: 732), known: phone)
        #expect(outside.content == screen)
    }

    @Test func aKnownSizeOfAnotherShapeIsNotTrusted() {
        // The foldable's inner screen while the mirror shows its outer one: map in window points instead.
        let geometry = MirroringGeometry.of(window: window, opaque: screen, known: PhonePoint(x: 800, y: 900))
        #expect(geometry.device == PhonePoint(x: 337, y: 732))
        #expect(MirroringGeometry.of(window: window, opaque: screen, known: nil).device == PhonePoint(x: 337, y: 732))
    }

    @Test func aLandscapeMirrorTakesTheKnownSizeTurned() {
        let landscape = MirroringGeometry.of(window: PhonePoint(x: 778, y: 400),
                                             opaque: PhoneRect(x: 8, y: 38, width: 732, height: 337), known: phone)
        #expect(landscape.device == PhonePoint(x: 956, y: 440))
    }
}

@Suite struct MirroringGesturePlanTests {
    let plan = MirroringGesturePlan(geometry: MirroringGeometry.of(window: window, opaque: screen, known: phone))

    @Test func aTapIsAShortPressAtTheWindowPoint() throws {
        let at = PhonePoint(x: 8, y: 38)
        #expect(try plan.tap(PhonePoint(x: 0, y: 0)) == [.move(at), .down(at, clicks: 1), .pause(milliseconds: 40), .up(at, clicks: 1)])
    }

    @Test func aDoubleTapCountsItsSecondPress() throws {
        let steps = try plan.doubleTap(PhonePoint(x: 0, y: 0))
        #expect(steps.filter { if case .down = $0 { true } else { false } }.count == 2)
        #expect(steps.contains(.down(PhonePoint(x: 8, y: 38), clicks: 2)))
    }

    @Test func aLongPressHoldsForItsSeconds() throws {
        let steps = try plan.longPress(PhonePoint(x: 0, y: 0), seconds: 1.2)
        #expect(steps[2] == .pause(milliseconds: 1200))
        #expect(try plan.longPress(PhonePoint(x: 0, y: 0), seconds: 60)[2] == .pause(milliseconds: 10000))
    }

    @Test func aSwipeMovesInStepsAndEndsAtItsTarget() throws {
        let steps = try plan.drag(from: PhonePoint(x: 220, y: 900), to: PhonePoint(x: 220, y: 100), seconds: 0.3)
        let drags = steps.compactMap { if case .drag(let p) = $0 { p } else { nil } }
        #expect(drags.count == 18) // 300 ms in 16 ms steps
        #expect(steps.first == .move(try plan.geometry.windowPoint(PhonePoint(x: 220, y: 900))))
        let end = try plan.geometry.windowPoint(PhonePoint(x: 220, y: 100))
        #expect(steps.last == .up(end, clicks: 1))
        #expect(drags.last == end)
        #expect(zip(drags, drags.dropFirst()).allSatisfy { $0.y > $1.y })
    }

    @Test func aDragHoldsBeforeMovingButNotLongerThanFiveSeconds() throws {
        let steps = try plan.drag(from: PhonePoint(x: 10, y: 10), to: PhonePoint(x: 20, y: 20), seconds: 0.1, hold: 30)
        #expect(steps[2] == .pause(milliseconds: 5000))
    }

    @Test func aGestureOffTheScreenIsRefusedBeforeAnythingIsSent() {
        #expect(throws: PhoneError.outsideScreen) { try plan.drag(from: PhonePoint(x: 10, y: 10), to: PhonePoint(x: 10, y: 2000), seconds: 0.2) }
    }

    @Test func textIsOneKeyPerCharacterWithItsCodeAndShift() {
        #expect(MirroringGesturePlan.text("aA!\n") == [
            .key(code: 0, flags: 0, text: "a"),
            .key(code: 0, flags: MirroringKeys.shift, text: "A"),
            .key(code: 18, flags: MirroringKeys.shift, text: "!"),
            .key(code: 36, flags: 0, text: "\r"),
        ])
        // A character on no US key still carries its text.
        #expect(MirroringGesturePlan.text("é") == [.key(code: 0, flags: 0, text: "é")])
    }

    @Test func namedKeysTakeModifiersAndRepeat() {
        #expect(MirroringGesturePlan.key("delete", modifiers: ["option"], count: 3)
            == Array(repeating: .key(code: 51, flags: MirroringKeys.option, text: nil), count: 3))
        #expect(MirroringGesturePlan.key("f13") == nil)
        #expect(MirroringGesturePlan.key("up", modifiers: ["hyper"]) == nil)
    }

    @Test func homeAndAppSwitcherAreViewMenuCommands() {
        #expect(MirroringGesturePlan.button(.home) == [.menu(key: "1", flags: MirroringKeys.command)])
        #expect(MirroringGesturePlan.button(.appSwitch) == [.menu(key: "2", flags: MirroringKeys.command)])
        #expect(MirroringGesturePlan.spotlight == [.menu(key: "3", flags: MirroringKeys.command)])
        #expect(MirroringGesturePlan.button(.lock) == nil)
        #expect(MirroringGesturePlan.button(.volumeUp) == nil)
    }
}

/// Answers the driver's requests as the helper would, and records them.
private final class FakeMirroringHost: MirroringHosting {
    private let state = Mutex<[[String: String]]>([])
    let connected: Bool
    let refusal: MirroringHostError?
    init(connected: Bool = true, refusal: MirroringHostError? = nil) {
        self.connected = connected
        self.refusal = refusal
    }

    /// Each request's op, and a step summary for `perform`.
    var requests: [[String: String]] { state.withLock { $0 } }

    func call(_ request: Data) async throws -> Data {
        let fields = try #require(try JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = fields["op"] as? String ?? ""
        let steps = (fields["steps"] as? [[String: Any]])?.map { $0["kind"] as? String ?? "?" }.joined(separator: ",") ?? ""
        state.withLock { $0.append(["op": op, "steps": steps, "content": "\(fields["content"] as? Bool ?? false)"]) }
        if let refusal { throw refusal }
        var answer: [String: Any] = ["pid": 42, "window": 7, "connected": connected,
                                     "frame": ["x": 2727, "y": 103, "width": window.x, "height": window.y]]
        if op == "screenshot" || fields["content"] as? Bool == true {
            answer["content"] = ["x": screen.x, "y": screen.y, "width": screen.width, "height": screen.height]
        }
        if op == "perform" { answer = ["posted": (fields["steps"] as? [Any])?.count ?? 0] }
        return try JSONSerialization.data(withJSONObject: answer)
    }
}

@Suite struct MirroringIPhoneDriverTests {
    let udid = "00008160-001074203A080036"
    static let anyPhone: @Sendable () async -> String? = { nil }
    static let unknown: @Sendable (String) async -> PhonePoint? = { _ in nil }

    @Test func readyOnlyWhenAPhoneIsConnected() async {
        #expect(await MirroringIPhoneDriver(host: FakeMirroringHost(), mirroredPhone: Self.anyPhone, knownScreen: Self.unknown).readiness(udid) == .ready)
        #expect(await MirroringIPhoneDriver(host: FakeMirroringHost(connected: false), mirroredPhone: Self.anyPhone, knownScreen: Self.unknown).readiness(udid)
            == .needsSetup(MirroringStrings.connect))
    }

    @Test func anotherMirroredPhoneIsNotThisOne() async {
        let driver = MirroringIPhoneDriver(host: FakeMirroringHost(), mirroredPhone: { "00008150-0005154E0E84401C" }, knownScreen: Self.unknown)
        #expect(await driver.readiness(udid) == .unavailable(MirroringStrings.otherPhone))
    }

    @Test func helperRefusalsBecomeOneSetupStep() async {
        let notRunning = MirroringHostError.parse("remote_host_unavailable: mirroring_not_running: iPhone Mirroring is not running")
        #expect(notRunning.code == "mirroring_not_running")
        // Set up but not running is ready: the first call starts it hidden (MirroringLaunchDriverTests).
        #expect(await MirroringIPhoneDriver(host: FakeMirroringHost(refusal: notRunning), mirroredPhone: Self.anyPhone, knownScreen: Self.unknown).readiness(udid) == .ready)
        let permission = MirroringHostError.parse("permission: Screen Recording permission is not granted to cmux Remote")
        #expect(await MirroringIPhoneDriver(host: FakeMirroringHost(refusal: permission), mirroredPhone: Self.anyPhone, knownScreen: Self.unknown).readiness(udid)
            == .needsSetup(MirroringStrings.permission))
        let off = MirroringHostError.parse("this cmux has no cmux Remote (the daemon does not run it)")
        #expect(off.code == MirroringHostError.unavailable)
        #expect(await MirroringIPhoneDriver(host: FakeMirroringHost(refusal: off), mirroredPhone: Self.anyPhone, knownScreen: Self.unknown).readiness(udid) == .unavailable(MirroringStrings.helperOff))
        // The app's daemon call wraps the refusal ("remote-host-call failed: ... [code]"): its "failed: " is not the
        // helper's code, and a worker that did not start is the helper being off.
        let notStarted = MirroringHostError.parse("remote-host-call failed: unavailable: cmux couldn't start Computer Use. Restart cmux. [remote_host_unavailable]")
        #expect(notStarted.code == MirroringHostError.unavailable)
        let wrapped = MirroringHostError.parse("remote-host-call failed: permission: Screen Recording permission is not granted [remote_host_unavailable]")
        #expect(wrapped == MirroringHostError(code: "permission", message: "Screen Recording permission is not granted"))
    }

    @Test func aTapMeasuresTheScreenOnceThenPostsSteps() async throws {
        let host = FakeMirroringHost()
        let driver = MirroringIPhoneDriver(host: host, mirroredPhone: Self.anyPhone, knownScreen: { _ in phone })
        #expect(try await driver.screenPoints(udid) == phone)
        try await driver.send(.tap(PhonePoint(x: 220, y: 478)), to: udid)
        try await driver.send(.tap(PhonePoint(x: 10, y: 10)), to: udid)
        let measured = host.requests.filter { $0["content"] == "true" }
        #expect(measured.count == 1) // one capture per window size
        #expect(host.requests.filter { $0["op"] == "perform" }.map { $0["steps"] } == ["move,down,pause,up", "move,down,pause,up"])
    }

    @Test func homeIsAMenuCommandAndLockIsUnsupported() async throws {
        let host = FakeMirroringHost()
        let driver = MirroringIPhoneDriver(host: host, mirroredPhone: Self.anyPhone, knownScreen: Self.unknown)
        try await driver.send(.button(.home), to: udid)
        #expect(host.requests.last?["steps"] == "menu")
        await #expect(throws: PhoneError.self) { try await driver.send(.button(.lock), to: udid) }
    }

    @Test func aScreenshotAsksForTheCroppedScreen() async throws {
        let host = FakeMirroringHost()
        try await MirroringIPhoneDriver(host: host, mirroredPhone: Self.anyPhone, knownScreen: Self.unknown).screenshot(udid, to: URL(fileURLWithPath: "/tmp/x.png"))
        #expect(host.requests.map { $0["op"] } == ["screenshot"])
    }
}

/// A helper that starts with iPhone Mirroring not running: `launch` starts it and answers its window once it
/// settled, with `prompt` (`prompt_kind`); `window`, `screenshot` and `perform` refuse until then.
private final class FakeLaunchingHost: MirroringHosting {
    private struct State {
        var running = false
        var ops: [String] = []
    }

    private let state = Mutex(State())
    let prompt: String
    let launchRefusal: MirroringHostError?
    let pausedAfterLaunch: Bool
    init(prompt: String = "none", launchRefusal: MirroringHostError? = nil, pausedAfterLaunch: Bool = false) {
        self.prompt = prompt
        self.launchRefusal = launchRefusal
        self.pausedAfterLaunch = pausedAfterLaunch
    }

    var ops: [String] { state.withLock { $0.ops } }

    func call(_ request: Data) async throws -> Data {
        let fields = try #require(try JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = fields["op"] as? String ?? ""
        let running = state.withLock { (state: inout State) -> Bool in
            state.ops.append(op)
            return state.running
        }
        if op == "launch" {
            if let launchRefusal { throw launchRefusal }
            #expect(fields["wait_ms"] as? Int == MirroringIPhoneDriver.launchWaitMilliseconds)
            state.withLock { $0.running = true }
            return try JSONSerialization.data(withJSONObject: Self.window(prompt: prompt, launched: !running))
        }
        guard running else { throw MirroringHostError(code: "mirroring_not_running", message: "iPhone Mirroring is not running") }
        if pausedAfterLaunch, op == "perform" || op == "screenshot" {
            throw MirroringHostError.parse("remote host refused: mirroring_in_use: iPhone Mirroring paused because the iPhone is unlocked")
        }
        var answer = Self.window(prompt: prompt, launched: false)
        if op == "screenshot" || fields["content"] as? Bool == true {
            answer["content"] = ["x": screen.x, "y": screen.y, "width": screen.width, "height": screen.height]
        }
        if op == "perform" { answer = ["posted": (fields["steps"] as? [Any])?.count ?? 0] }
        return try JSONSerialization.data(withJSONObject: answer)
    }

    static func window(prompt: String, launched: Bool) -> [String: Any] {
        ["pid": 42, "window": 7, "connected": prompt == "none", "prompt_kind": prompt, "launched": launched,
         "frame": ["x": 2727, "y": 103, "width": windowSize.x, "height": windowSize.y]]
    }
}

/// iPhone Mirroring set up but not running: the driver starts it hidden through the helper and goes on.
@Suite struct MirroringLaunchDriverTests {
    let udid = "00008160-001074203A080036"
    static let anyPhone: @Sendable () async -> String? = { nil }

    func driver(_ host: any MirroringHosting) -> MirroringIPhoneDriver {
        MirroringIPhoneDriver(host: host, mirroredPhone: Self.anyPhone, knownScreen: { _ in phone })
    }

    @Test func notRunningIsReadyAndReadinessNeverStartsIt() async {
        let host = FakeLaunchingHost()
        #expect(await driver(host).readiness(udid) == .ready)
        #expect(!host.ops.contains("launch"), "a status check never opens iPhone Mirroring")
    }

    @Test func aTapStartsMirroringOnceThenPosts() async throws {
        let host = FakeLaunchingHost()
        let driver = driver(host)
        try await driver.send(.tap(PhonePoint(x: 220, y: 478)), to: udid)
        try await driver.send(.tap(PhonePoint(x: 10, y: 10)), to: udid)
        #expect(host.ops.filter { $0 == "launch" }.count == 1)
        #expect(host.ops.first == "window" && host.ops[1] == "launch")
        #expect(host.ops.filter { $0 == "perform" }.count == 2)
    }

    @Test func aScreenshotStartsMirroringThenCaptures() async throws {
        let host = FakeLaunchingHost()
        try await driver(host).screenshot(udid, to: URL(fileURLWithPath: "/tmp/x.png"))
        #expect(host.ops == ["screenshot", "launch", "screenshot"])
    }

    @Test func aStartedMirrorThatAsksToConnectIsASetupStepNotARawError() async {
        let host = FakeLaunchingHost(prompt: "connect")
        await #expect(throws: PhoneError.driverNotReady(kind: .mirroring, why: .needsSetup(MirroringStrings.connect))) {
            try await driver(host).send(.tap(PhonePoint(x: 10, y: 10)), to: udid)
        }
        #expect(!host.ops.contains("perform"), "nothing is posted onto a connect prompt")
    }

    @Test func aStartFailureSaysToOpenIt() async {
        let host = FakeLaunchingHost(launchRefusal: MirroringHostError(code: "mirroring_no_window", message: "iPhone Mirroring has no window"))
        await #expect(throws: PhoneError.driverNotReady(kind: .mirroring, why: .needsSetup(MirroringStrings.open))) {
            try await driver(host).send(.button(.home), to: udid)
        }
    }

    @Test func anUnlockedPhoneSaysToLockIt() async {
        // Paused while the agent works: the helper refuses with mirroring_in_use.
        let paused = FakeLaunchingHost(pausedAfterLaunch: true)
        await #expect(throws: PhoneError.mirroringPaused) { try await driver(paused).send(.button(.home), to: udid) }
        await #expect(throws: PhoneError.mirroringPaused) {
            try await driver(paused).screenshot(udid, to: URL(fileURLWithPath: "/tmp/x.png"))
        }
        // Started into the paused prompt.
        let inUse = FakeLaunchingHost(prompt: "in_use")
        await #expect(throws: PhoneError.mirroringPaused) { try await driver(inUse).send(.tap(PhonePoint(x: 10, y: 10)), to: udid) }
        #expect(await driver(inUse).readiness(udid) == .needsSetup(MirroringStrings.lockPhone))
        #expect(PhoneErrorCopy.sentence(PhoneError.mirroringPaused) == "Lock the iPhone to mirror it.")
        #expect(MirroringIPhoneDriver.readiness(for: .parse("mirroring_in_use: paused")) == .needsSetup(MirroringStrings.lockPhone))
    }
}
