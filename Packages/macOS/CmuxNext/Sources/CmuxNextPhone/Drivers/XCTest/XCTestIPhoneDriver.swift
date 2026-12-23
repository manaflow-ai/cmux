import CmuxNextCompat
import CmuxNextWakeups
public import Foundation
import ImageIO
import Security
import UniformTypeIdentifiers

/// The `xctest` real-iPhone driver: a UI-test runner cmux installs on a phone in Developer Mode
/// (cmux-next-ios/PhoneDriverRunner) serves screenshots, touches, keys, buttons and the accessibility tree from
/// XCTest's own event synthesis; this side starts it with `xcodebuild test-without-building`, keeps it running,
/// and talks to it over USB.
///
/// Transport: usbmuxd first (`/var/run/usbmuxd`, the cable path every iOS tool uses, no CoreDevice tunnel
/// needed); when usbmuxd does not list the phone (CoreDevice reaches some phones only through its own tunnel, as
/// it did the foldable on iOS 27), a TCP connection to the phone's end of the CoreDevice tunnel, which only this
/// paired Mac can route to. Either way every connection opens with a token only this Mac and this runner session
/// know: the runner's loopback port is reachable from other apps on the phone, the token keeps them out.
///
/// Socket calls block, so they run on a ``BackgroundWork`` system lane, never on the cooperative pool.
public final class XCTestIPhoneDriver: IPhoneDeviceDriver {
    public let kind = IPhoneDriverKind.xctest

    private let runner: any PhoneCommandRunning
    private let usbmux: UsbmuxClient
    private let build: @Sendable () -> XCTestRunnerBuild
    private let port: UInt16
    private let replyTimeout: TimeInterval
    private let sessions = XCTestSessions()
    private let work = BackgroundWork(label: "com.cmuxterm.next.phone.xctest")

    /// - Parameters:
    ///   - runner: runs `xcrun devicectl` and `xcrun xcodebuild` (with the app's Xcode as `DEVELOPER_DIR`).
    ///   - build: where the signed runner build is (``XCTestRunnerBuild/installed(environment:home:)``).
    ///   - port: the runner's port on the phone.
    ///   - replyTimeout: how long one request waits for its reply (``PhoneDriverWire/timeout(for:base:)`` adds
    ///     typing and gesture time). Starting the runner has its own, longer limit.
    public init(runner: any PhoneCommandRunning, usbmux: UsbmuxClient = UsbmuxClient(),
                build: @escaping @Sendable () -> XCTestRunnerBuild = { .installed() }, port: UInt16 = PhoneDriverWire.port,
                replyTimeout: TimeInterval = PhoneDriverWire.replyTimeout) {
        self.runner = runner
        self.usbmux = usbmux
        self.build = build
        self.port = port
        self.replyTimeout = replyTimeout
    }

    // MARK: IPhoneDeviceDriver

    public func readiness(_ udid: String) async -> IPhoneDriverReadiness {
        if await sessions.session(udid) != nil { return .ready }
        guard let state = try? await phoneState(udid) else { return .needsSetup(XCTestSetupStep.notConnected) }
        if !state.developerMode { return .needsSetup(XCTestSetupStep.developerMode) }
        if !state.paired { return .needsSetup(XCTestSetupStep.trustMac) }
        if await currentBuild().xctestrun == nil { return .needsSetup(XCTestSetupStep.installDriver) }
        if let step = await sessions.lastSetupStep(udid) { return .needsSetup(step) }
        return .ready
    }

    public func screenshot(_ udid: String, to file: URL) async throws {
        let reply = try await call(udid, ["cmd": "screenshot", "format": "png"])
        let points = try await screenPoints(udid)
        let png = reply.payload
        try await work.run(.userVisible, mayBlock: .files) {
            try Self.writeUpright(png, longestSide: max(points.x, points.y), to: file)
        }
    }

    public func screenPoints(_ udid: String) async throws -> PhonePoint {
        let fields = try await call(udid, ["cmd": "size"]).fields
        guard let width = (fields["width"] as? NSNumber)?.doubleValue, let height = (fields["height"] as? NSNumber)?.doubleValue else {
            throw PhoneError.unreadable(what: "the iPhone's screen size")
        }
        return PhonePoint(x: width, y: height)
    }

    public func send(_ input: PhoneInput, to udid: String) async throws {
        guard let request = PhoneDriverWire.request(for: input) else {
            throw PhoneError.unsupported(mode: .device, what: "\(input.kind) (xctest driver)")
        }
        try await perform(request, on: udid)
    }

    public func accessibilityTree(_ udid: String) async throws -> PhoneElement {
        let fields = try await call(udid, ["cmd": "tree"]).fields
        guard let root = fields["root"] as? [String: Any] else { throw PhoneError.unreadable(what: "the iPhone's screen elements") }
        return PhoneDriverWire.element(root)
    }

    // MARK: more

    /// Sends one runner request built by ``PhoneDriverWire`` (double tap, long press, drag, key).
    public func perform(_ request: [String: Any], on udid: String) async throws {
        _ = try await call(udid, request)
    }

    /// Starts the runner on `udid` now (it otherwise starts on first use). Returns how long it took.
    @discardableResult
    public func start(_ udid: String) async throws -> Duration {
        let clock = ContinuousClock()
        let began = clock.now
        _ = try await session(udid)
        return clock.now - began
    }

    /// Ends the runner on `udid` (the test returns; the phone goes back to whatever it showed).
    public func stop(_ udid: String) async {
        guard let session = await sessions.remove(udid) else { return }
        if let frame = try? PhoneDriverWire.frame(["cmd": "stop"]) {
            _ = try? await exchange(session, frame, timeout: 5)
        }
        await session.closeAll()
        await session.process?.interrupt()
    }

    // MARK: sessions

    /// One request and its reply. Waiting for the reply is bounded (``PhoneDriverWire/timeout(for:base:)``); a runner
    /// that took the request and never answered (XCTest stuck synthesizing an event) is ended, so the call fails
    /// with ``PhoneError/timedOut(what:)`` and the next one starts a fresh runner.
    private func call(_ udid: String, _ request: [String: Any]) async throws -> PhoneDriverReply {
        let frame = try PhoneDriverWire.frame(request)
        let timeout = PhoneDriverWire.timeout(for: request, base: replyTimeout)
        let session = try await session(udid)
        do {
            return try await exchange(session, frame, timeout: timeout)
        } catch let error as PhoneDriverError {
            throw error
        } catch PhoneError.timedOut {
            await end(udid, session)
            throw PhoneError.timedOut(what: request["cmd"] as? String ?? "request")
        } catch {
            // Not even a fresh connection reached the runner (cable out, XCTest ended the test): start it again.
            await end(udid, session)
            let fresh = try await self.session(udid)
            return try await exchange(fresh, frame, timeout: timeout)
        }
    }

    /// Forgets `session` and ends its runner, so a new one does not start beside it.
    private func end(_ udid: String, _ session: XCTestSession) async {
        await sessions.drop(udid, session)
        await session.closeAll()
        await session.process?.interrupt()
    }

    /// One request and its reply on one of `session`'s connections: an idle one when there is one, else a new one.
    /// A reused connection that broke (the runner restarted, the phone slept) is replaced once.
    private func exchange(_ session: XCTestSession, _ frame: Data, timeout: TimeInterval) async throws -> PhoneDriverReply {
        let reused = await session.take()
        do {
            return try await exchange(session, frame, timeout: timeout, on: reused)
        } catch where reused != nil && !(error is PhoneDriverError) && !(error is PhoneError) {
            return try await exchange(session, frame, timeout: timeout, on: nil)
        }
    }

    private func exchange(_ session: XCTestSession, _ frame: Data, timeout: TimeInterval, on reused: PhoneSocket?) async throws
        -> PhoneDriverReply {
        let open = session.open
        let (socket, reply) = try await work.run(.userVisible, mayBlock: .system) { () throws -> (PhoneSocket, PhoneDriverReply) in
            let socket = try reused ?? open()
            do {
                return (socket, try Self.roundTrip(socket, frame, timeout: timeout))
            } catch {
                socket.close()
                throw error
            }
        }
        await session.give(socket)
        return try reply.checked()
    }

    private static func roundTrip(_ socket: PhoneSocket, _ frame: Data, timeout: TimeInterval) throws -> PhoneDriverReply {
        socket.setReceiveTimeout(timeout)
        do {
            try socket.write(frame)
            return try PhoneDriverWire.readReply(socket)
        } catch let error as POSIXError where error.code == .ETIMEDOUT {
            throw PhoneError.timedOut(what: "request")
        }
    }

    private func session(_ udid: String) async throws -> XCTestSession {
        if let session = await sessions.session(udid) { return session }
        return try await sessions.starting(udid) { try await self.launch(udid) }
    }

    private func launch(_ udid: String) async throws -> XCTestSession {
        do {
            return try await launchOnce(udid)
        } catch PhoneDriverError.notReachable(let detail) where detail.contains("process identifier of the launched application") {
            // A runner left from an earlier cmux run was still up: xcodebuild's launch replaced it but lost the
            // new process's id. The second launch finds the phone free.
            return try await launchOnce(udid)
        }
    }

    private func launchOnce(_ udid: String) async throws -> XCTestSession {
        let state = try await phoneState(udid)
        guard state.developerMode else { throw PhoneError.driverNotReady(kind: .xctest, why: .needsSetup(XCTestSetupStep.developerMode)) }
        let token = Self.newToken()
        // A runner already serving this phone (left from an earlier cmux run) answers only its own token, so
        // a fresh one is started; XCTest replaces the old test run.
        var environment = ["CMUX_PHONE_DRIVER_TOKEN": token, "CMUX_PHONE_DRIVER_PORT": String(port)]
        if let tunnel = state.tunnelAddress { environment["CMUX_PHONE_DRIVER_BIND"] = tunnel }
        let runBuild = await currentBuild()
        guard runBuild.xctestrun != nil else { throw PhoneError.driverNotReady(kind: .xctest, why: .needsSetup(XCTestSetupStep.installDriver)) }
        let sessionEnvironment = environment
        let sessionFile = try await work.run(.userVisible, mayBlock: .files) { try runBuild.session(environment: sessionEnvironment, name: udid) }
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-phone-driver-\(udid).log")
        let process = try await runner.start([
            "xcodebuild", "test-without-building", "-xctestrun", sessionFile.path, "-destination", "id=\(udid)",
            "-only-testing:CmuxPhoneDriverRunner/DriverRunnerTests/testServe",
            "-test-timeouts-enabled", "NO", "-collect-test-diagnostics", "never",
        ], stdoutFile: log)
        let session = XCTestSession(token: token, process: process) { [usbmux, port, tunnel = state.tunnelAddress] in
            let socket = try Self.open(udid, usbmux: usbmux, tunnel: tunnel, port: port)
            do {
                let hello = try Self.roundTrip(socket, try PhoneDriverWire.frame(["cmd": "hello", "token": token]), timeout: 10)
                _ = try hello.checked()
                return socket
            } catch {
                socket.close()
                throw error
            }
        }
        do {
            try await waitUntilServing(session, timeout: .seconds(120), log: log)
            await sessions.clearSetupStep(udid)
            return session
        } catch {
            await process.interrupt()
            let printed = await read(log)
            if let step = XCTestSetupStep.step(forStartFailure: printed) {
                await sessions.setSetupStep(udid, step)
                throw PhoneError.driverNotReady(kind: .xctest, why: .needsSetup(step))
            }
            throw error
        }
    }

    /// Opens the first connection to a starting runner: retried with backoff after each refusal (the runner listens
    /// a few seconds after xcodebuild starts) until `timeout`, and given up at once when xcodebuild has ended.
    private func waitUntilServing(_ session: XCTestSession, timeout: Duration, log: URL) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var backoff = Backoff(initial: .milliseconds(200), maximum: .seconds(1))
        var lastError: any Error = PhoneDriverError.notReachable(detail: "the runner did not start")
        let open = session.open
        while clock.now < deadline {
            do {
                let socket = try await work.run(.userVisible, mayBlock: .system) { try open() }
                await session.give(socket)
                return
            } catch let error as PhoneDriverError {
                if case .refused(code: "unauthorized", _) = error { lastError = error } else { throw error }
            } catch {
                lastError = error
            }
            let printed = await read(log)
            if printed.contains("** TEST EXECUTE FAILED **") || printed.contains("Testing failed:") {
                throw PhoneDriverError.notReachable(detail: "xcodebuild ended: \(printed.suffix(2_000))")
            }
            try await backoff.wait(owner: "phone.xctest.start")
        }
        throw PhoneDriverError.notReachable(detail: "\(lastError)")
    }

    private static func open(_ udid: String, usbmux: UsbmuxClient, tunnel: String?, port: UInt16) throws -> PhoneSocket {
        if let device = (try? usbmux.devices())?.first(where: { $0.matches(udid) && $0.connectionType == "USB" }) {
            return try usbmux.connect(deviceID: device.deviceID, port: port)
        }
        guard let tunnel else { throw PhoneDriverError.notReachable(detail: "the phone is neither on usbmuxd nor on a CoreDevice tunnel") }
        return try PhoneSocket.tcp(host: tunnel, port: port, timeout: 3)
    }

    private func phoneState(_ udid: String) async throws -> XCTestPhoneState {
        let result = try await runner.run(["devicectl", "device", "info", "details", "--device", udid, "--json-output", "-", "--quiet"],
                                          deadline: .seconds(20))
        guard result.status == 0 else {
            throw PhoneError.commandFailed(command: "devicectl device info details", status: result.status, stderr: result.stderr)
        }
        return try XCTestPhoneState.parse(devicectlDetails: result.stdout)
    }

    private func currentBuild() async -> XCTestRunnerBuild {
        let build = build
        return (try? await work.run(.userVisible, mayBlock: .files) { build() }) ?? XCTestRunnerBuild(xctestrun: nil)
    }

    private func read(_ log: URL) async -> String {
        (try? await work.run(.userVisible, mayBlock: .files) { try String(blockingContentsOf: log, encoding: .utf8) }) ?? ""
    }

    static func newToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// The runner's PNG (the display's native buffer, its orientation in the image's metadata) turned upright and
    /// scaled so one pixel is one point, as PNG at `file`.
    static func writeUpright(_ png: Data, longestSide points: Double, to file: URL) throws {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil) else { throw PhoneError.unreadable(what: "the iPhone's screenshot") }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(points.rounded()),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw PhoneError.unreadable(what: "the iPhone's screenshot")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw PhoneError.unreadable(what: "the iPhone's screenshot") }
    }
}

/// One running runner: its token, its xcodebuild, and its idle connections. A request takes an idle connection
/// (or opens one), uses it alone, and gives it back, so no lock is held across socket IO and requests to one phone
/// can overlap (the runner serves each connection on its own thread).
actor XCTestSession {
    nonisolated let token: String
    nonisolated let process: (any PhoneRunningCommand)?
    /// Opens and authenticates a new connection (blocking; run it on a lane).
    nonisolated let open: @Sendable () throws -> PhoneSocket
    private var idle: [PhoneSocket] = []

    init(token: String, process: (any PhoneRunningCommand)?, open: @escaping @Sendable () throws -> PhoneSocket) {
        self.token = token
        self.process = process
        self.open = open
    }

    func take() -> PhoneSocket? { idle.popLast() }

    func give(_ socket: PhoneSocket) {
        // A few spare connections are enough: requests to one phone rarely overlap.
        if idle.count < 4 { idle.append(socket) } else { socket.close() }
    }

    func closeAll() {
        idle.forEach { $0.close() }
        idle.removeAll()
    }
}

/// The runner sessions by phone, one start at a time per phone.
actor XCTestSessions {
    private var sessions: [String: XCTestSession] = [:]
    private var starts: [String: Task<XCTestSession, any Error>] = [:]
    private var setupSteps: [String: String] = [:]

    func session(_ udid: String) -> XCTestSession? { sessions[udid] }
    func remove(_ udid: String) -> XCTestSession? { sessions.removeValue(forKey: udid) }
    func lastSetupStep(_ udid: String) -> String? { setupSteps[udid] }
    func setSetupStep(_ udid: String, _ step: String) { setupSteps[udid] = step }
    func clearSetupStep(_ udid: String) { setupSteps[udid] = nil }

    /// Forgets `session` for `udid` unless a newer one replaced it already.
    func drop(_ udid: String, _ session: XCTestSession) {
        if sessions[udid] === session { sessions[udid] = nil }
    }

    func starting(_ udid: String, _ start: @escaping @Sendable () async throws -> XCTestSession) async throws -> XCTestSession {
        if let session = sessions[udid] { return session }
        if let running = starts[udid] { return try await running.value }
        // task-owner: one runner start per phone; every caller awaits it, and it ends with the start.
        let task = Task(priority: .userInitiated) { try await start() }
        starts[udid] = task
        defer { starts[udid] = nil }
        let session = try await task.value
        sessions[udid] = session
        return session
    }
}

extension IPhoneDriverKind {
    /// The xctest driver on the app's Xcode. The app's driver list registers it with one line:
    /// `IPhoneDrivers([IPhoneDriverKind.xctestDriver(developerDirectory: simulatorKit.developerDirectory), ...])`.
    public static func xctestDriver(developerDirectory: String?) -> any IPhoneDeviceDriver {
        XCTestIPhoneDriver(runner: PhoneProcessRunner(developerDirectory: developerDirectory))
    }
}
