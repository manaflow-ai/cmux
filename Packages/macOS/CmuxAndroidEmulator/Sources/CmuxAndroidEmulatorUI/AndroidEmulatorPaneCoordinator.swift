import CmuxAndroidEmulator
import CoreGraphics
import Darwin
import Foundation
import os
import Observation

/// Main-actor model for one Android Emulator pane: device selection, the gRPC session,
/// the live frame, and the input/agent operations routed to it.
///
/// Ownership rule: the pane may shut down only an emulator it booted itself, identified by
/// the emulator's process id. Attached emulators (Android Studio's, another pane's) are
/// only ever detached from.
@MainActor
@Observable
public final class AndroidEmulatorPaneCoordinator {
    public enum Status: Equatable, Sendable {
        /// No device yet; the picker is shown.
        case choosingDevice
        case launching(deviceName: String)
        case booting(deviceName: String)
        case streaming
        case failed(message: String)
    }

    public enum OperationError: Error, CustomStringConvertible, Equatable {
        case notConnected
        case sdkNotFound
        case unknownDevice(String)

        public var description: String {
            switch self {
            case .notConnected:
                return String(localized: "androidEmulator.error.notConnected", defaultValue: "The Android Emulator pane is not connected to a device.", bundle: .main)
            case .sdkNotFound:
                return String(localized: "androidEmulator.error.sdkNotFound", defaultValue: "Android SDK not found. Install Android Studio or set ANDROID_HOME.", bundle: .main)
            case let .unknownDevice(name):
                return String(localized: "androidEmulator.error.unknownDevice", defaultValue: "No Android Virtual Device named \(name).", bundle: .main)
            }
        }
    }

    /// An emulator this pane booted and is therefore responsible for shutting down.
    private struct OwnedEmulator: @unchecked Sendable {
        let process: Process
        let emulator: RunningEmulator
    }

    /// Pane-UI input, delivered strictly in order by one pump per connection.
    private enum InputCommand: Sendable {
        case touch(x: Int, y: Int, pressed: Bool)
        case type(String)
        case key(AndroidEmulatorKey)
        case swipe(from: CGPoint, to: CGPoint, milliseconds: Int)
    }

    public private(set) var status: Status = .choosingDevice
    public private(set) var availableDevices: [AndroidVirtualDevice] = []
    public private(set) var runningEmulators: [RunningEmulator] = []
    /// The emulator this pane renders, once connected.
    public private(set) var emulator: RunningEmulator?
    public private(set) var deviceSize: CGSize = .zero
    public private(set) var frame: CGImage?
    public private(set) var framesPerSecond: Int = 0
    /// The AVD to restore or boot, remembered for session persistence.
    public private(set) var preferredAVDID: String?

    /// True when this pane booted the emulator and therefore shuts it down on close.
    public var ownsEmulator: Bool { owned != nil }

    public var displayName: String {
        emulator?.avdName ?? availableDevices.first { $0.id == preferredAVDID }?.displayName ?? preferredAVDID ?? ""
    }

    @ObservationIgnored private let sdk: AndroidSDK?
    @ObservationIgnored private var owned: OwnedEmulator?
    @ObservationIgnored private var controller: AndroidEmulatorController?
    /// Bumped by every start/attach/disconnect; async steps from an older generation are dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var inputPumpTask: Task<Void, Never>?
    @ObservationIgnored private var inputContinuation: AsyncStream<InputCommand>.Continuation?
    @ObservationIgnored private var requestedStreamSize: CGSize = .zero
    @ObservationIgnored private var frameTimes: [ContinuousClock.Instant] = []
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var isVisible = false

    public init(sdk: AndroidSDK? = AndroidSDK.locate(), preferredAVDID: String? = nil, bootIfNeeded: Bool = true) {
        self.sdk = sdk
        self.preferredAVDID = preferredAVDID
        refreshDevices()
        if let preferredAVDID {
            if let running = RunningEmulator.instance(of: preferredAVDID, in: runningEmulators) {
                attach(to: running)
            } else if bootIfNeeded {
                start(avdID: preferredAVDID)
            }
        } else if sdk == nil {
            status = .failed(message: OperationError.sdkNotFound.description)
        }
    }

    // MARK: Devices

    public func refreshDevices() {
        availableDevices = AndroidVirtualDevice.list()
        runningEmulators = RunningEmulator.discover().filter { !Self.isShuttingDown(pid: $0.pid) }
    }

    /// Shows `avdID`: reconnects to this pane's own instance, attaches to someone else's
    /// running instance, or boots it headless.
    public func start(avdID: String) {
        refreshDevices()
        preferredAVDID = avdID
        if let owned, owned.emulator.avdID == avdID, isOwnedEmulatorAlive(owned) {
            connect(to: owned.emulator)
            return
        }
        if let running = RunningEmulator.instance(of: avdID, in: runningEmulators) {
            attach(to: running)
            return
        }
        guard let sdk else {
            status = .failed(message: OperationError.sdkNotFound.description)
            return
        }
        shutDownOwnedEmulator()
        let token = disconnect()
        let name = availableDevices.first { $0.id == avdID }?.displayName ?? avdID
        status = .launching(deviceName: name)
        connectTask = Task { [weak self] in
            do {
                // The launcher terminates its process itself if this task is cancelled.
                let (process, emulator) = try await AndroidEmulatorLauncher(sdk: sdk).launch(avdID: avdID)
                guard let self, self.generation == token, !Task.isCancelled else {
                    // Nothing owns this launch any more: stop the VM it spawned. Awaited, so
                    // a quit that tracks this task waits for the VM to go too.
                    let leftover = OwnedEmulator(process: process, emulator: emulator)
                    await Self.beginShutdown(of: leftover, using: nil).value
                    return
                }
                self.owned = OwnedEmulator(process: process, emulator: emulator)
                await self.runConnection(to: emulator, generation: token)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.generation == token else { return }
                self.fail(error)
            }
        }
    }

    /// Mirrors a running emulator. Ownership is kept only when it is this pane's own instance.
    public func attach(to running: RunningEmulator) {
        // An emulator that is being shut down must not be reattached: the pending kill
        // would end the new session.
        guard !Self.isShuttingDown(pid: running.pid) else {
            refreshDevices()
            return
        }
        if let owned, owned.emulator.pid != running.pid {
            shutDownOwnedEmulator()
        }
        // An emulator without a known AVD is never saved for restore to match again.
        preferredAVDID = running.hasKnownAVD ? running.avdID : nil
        connect(to: running)
    }

    private func connect(to running: RunningEmulator) {
        let token = disconnect()
        status = .booting(deviceName: running.avdName)
        connectTask = Task { [weak self] in
            await self?.runConnection(to: running, generation: token)
        }
    }

    private func runConnection(to running: RunningEmulator, generation token: Int) async {
        status = .booting(deviceName: running.avdName)
        do {
            let controller = try await AndroidEmulatorController.connect(to: running)
            guard generation == token, !Task.isCancelled else {
                controller.close()
                return
            }
            self.controller = controller
            emulator = running
            try await controller.waitUntilBooted()
            let size = try await controller.displaySize()
            guard generation == token, !Task.isCancelled else { return }
            deviceSize = size
            status = .streaming
            startHeartbeat(controller)
            startInputPump(controller)
            restartStream()
        } catch is CancellationError {
            return
        } catch {
            guard generation == token else { return }
            fail(error)
        }
    }

    /// Keeps a booted emulator inside its `-idle-grpc-timeout` while this pane exists, even
    /// when the pane is hidden and not streaming. If cmux dies, the heartbeat stops and the
    /// emulator shuts itself down.
    private func startHeartbeat(_ controller: AndroidEmulatorController) {
        heartbeatTask?.cancel()
        heartbeatTask = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: AndroidEmulatorLauncher.heartbeatInterval)
                guard !Task.isCancelled else { return }
                _ = try? await controller.isBooted()
            }
        }
    }

    /// One serial consumer per connection, so a drag's samples, typed characters and
    /// scroll swipes reach the emulator in the order they happened.
    private func startInputPump(_ controller: AndroidEmulatorController) {
        inputContinuation?.finish()
        inputPumpTask?.cancel()
        let (stream, continuation) = AsyncStream<InputCommand>.makeStream(bufferingPolicy: .unbounded)
        inputContinuation = continuation
        let scrollSwipeInFlight = self.scrollSwipeInFlight
        scrollSwipeInFlight.withLock { $0 = false }
        inputPumpTask = Task.detached {
            for await command in stream {
                switch command {
                case let .touch(x, y, pressed):
                    try? await controller.touch(x: x, y: y, pressed: pressed)
                case let .type(text):
                    try? await controller.type(text)
                case let .key(key):
                    try? await controller.press(key)
                case let .swipe(start, end, milliseconds):
                    try? await controller.swipe(from: start, to: end, durationMilliseconds: milliseconds)
                    scrollSwipeInFlight.withLock { $0 = false }
                }
            }
        }
    }

    private static let log = Logger(subsystem: "com.cmuxterm.app", category: "android-emulator")

    private func fail(_ error: any Error) {
        // Implementation detail (NIO, HTTP/2, process stderr) goes to the log, not the pane.
        Self.log.error("Android Emulator pane failed: \(String(describing: error), privacy: .private)")
        status = .failed(message: Self.userMessage(for: error))
    }

    static func userMessage(for error: any Error) -> String {
        switch error {
        case let error as OperationError:
            return error.description
        case let error as AndroidEmulatorLauncher.LaunchError:
            switch error {
            case .sdkNotFound:
                return OperationError.sdkNotFound.description
            case .noFreePorts:
                return String(localized: "androidEmulator.error.noFreePorts", defaultValue: "No free ports are available to start the emulator.", bundle: .main)
            case let .exitedEarly(status, _):
                return String(localized: "androidEmulator.error.launchExited", defaultValue: "The emulator exited while starting (status \(Int(status))).", bundle: .main)
            case let .timedOut(avd):
                return String(localized: "androidEmulator.error.launchTimedOut", defaultValue: "Timed out waiting for \(avd) to start.", bundle: .main)
            }
        case is EmulatorGRPCError:
            return String(localized: "androidEmulator.error.connectionLost", defaultValue: "Lost the connection to the emulator.", bundle: .main)
        default:
            return String(localized: "androidEmulator.error.unknown", defaultValue: "The Android Emulator could not be reached.", bundle: .main)
        }
    }

    // MARK: Streaming

    /// Called by the view whenever its drawn size changes, in device-independent pixels × backing scale.
    public func updateStreamSize(_ size: CGSize) {
        let rounded = CGSize(width: size.width.rounded(), height: size.height.rounded())
        guard rounded.width > 0, rounded.height > 0,
              abs(rounded.width - requestedStreamSize.width) >= 2 || abs(rounded.height - requestedStreamSize.height) >= 2
        else { return }
        requestedStreamSize = rounded
        if status == .streaming { restartStream() }
    }

    /// Pauses frame delivery while the pane is offscreen.
    public func setVisibleInUI(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        if visible {
            if status == .streaming { restartStream() }
        } else {
            streamTask?.cancel()
            streamTask = nil
        }
    }

    public func setActive(_ active: Bool) {
        isActive = active
    }

    private func restartStream() {
        streamTask?.cancel()
        guard let controller, isVisible else { return }
        let size = requestedStreamSize == .zero ? deviceSize : requestedStreamSize
        let token = generation
        streamTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await controller.streamFrames(fitting: size) { @Sendable [weak self] frame in
                        await self?.present(frame, generation: token)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard controller.isConnected else {
                        if let self, self.generation == token { self.fail(error) }
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    private func present(_ newFrame: AndroidEmulatorFrame, generation token: Int) {
        guard generation == token else { return }
        frame = newFrame.makeCGImage()
        let now = ContinuousClock.now
        frameTimes.append(now)
        frameTimes.removeAll { now - $0 > .seconds(1) }
        framesPerSecond = frameTimes.count
    }

    // MARK: Input from the pane UI (ordered, fire-and-forget)

    @ObservationIgnored private let scrollSwipeInFlight = OSAllocatedUnfairLock(initialState: false)

    private func enqueue(_ command: InputCommand) {
        guard status == .streaming else { return }
        inputContinuation?.yield(command)
    }

    public func touch(at point: CGPoint, pressed: Bool) {
        enqueue(.touch(x: Int(point.x), y: Int(point.y), pressed: pressed))
    }

    public func typeFromKeyboard(_ text: String) {
        enqueue(.type(text))
    }

    public func pressFromKeyboard(_ key: AndroidEmulatorKey) {
        enqueue(.key(key))
    }

    /// Scroll follows the current gesture, not a backlog: while one scroll swipe is still
    /// playing, further scroll events are dropped instead of queued behind it.
    public func swipeFromScroll(from start: CGPoint, to end: CGPoint, milliseconds: Int) {
        guard status == .streaming else { return }
        let accepted = scrollSwipeInFlight.withLock { inFlight -> Bool in
            if inFlight { return false }
            inFlight = true
            return true
        }
        guard accepted else { return }
        enqueue(.swipe(from: start, to: end, milliseconds: milliseconds))
    }

    // MARK: Agent operations (awaited, report errors)

    private func requireController() throws -> AndroidEmulatorController {
        guard let controller, status == .streaming else { throw OperationError.notConnected }
        return controller
    }

    public func tap(x: Int, y: Int) async throws {
        try await requireController().tap(x: x, y: y)
    }

    public func longPress(x: Int, y: Int, milliseconds: Int) async throws {
        try await requireController().longPress(x: x, y: y, duration: .milliseconds(milliseconds))
    }

    public func swipe(from start: CGPoint, to end: CGPoint, milliseconds: Int) async throws {
        try await requireController().swipe(from: start, to: end, durationMilliseconds: milliseconds)
    }

    public func type(_ text: String) async throws {
        try await requireController().type(text)
    }

    public func press(_ key: AndroidEmulatorKey) async throws {
        try await requireController().press(key)
    }

    /// Full-resolution PNG, taken once the screen stops changing (unless `settle` is false).
    public func screenshotPNG(settle: Bool = true) async throws -> (png: Data, settled: Bool) {
        let controller = try requireController()
        let settled = settle ? try await controller.waitForStableScreen() : false
        return (try await controller.screenshotPNG(), settled)
    }

    /// The parsed UI tree, dumped once the screen stops changing.
    public func uiHierarchy(settle: Bool = true) async throws -> (xml: String, hierarchy: AndroidUIHierarchy) {
        if settle { try await requireController().waitForStableScreen() }
        let xml = try await adb().uiHierarchyXML()
        return (xml, try AndroidUIHierarchy(xml: xml))
    }

    private func adb() throws -> AndroidDebugBridge {
        guard let sdk else { throw OperationError.sdkNotFound }
        guard let emulator, status == .streaming else { throw OperationError.notConnected }
        return AndroidDebugBridge(sdk: sdk, serial: emulator.adbSerial)
    }

    public func foregroundActivity() async throws -> String? {
        try await adb().foregroundActivity()
    }

    public func install(apk: URL) async throws -> String {
        try await adb().install(apk: apk)
    }

    // MARK: Lifecycle

    /// Returns to the device picker, shutting down an emulator this pane booted.
    public func stop() {
        shutDownOwnedEmulator()
        disconnect()
        preferredAVDID = nil
        status = .choosingDevice
        refreshDevices()
    }

    /// Releases the session when the pane closes.
    public func close() {
        shutDownOwnedEmulator()
        disconnect()
    }

    /// Synchronously shuts down an emulator this pane booted. Used when cmux quits, where
    /// nothing can be awaited; emulators the pane only attached to are left running.
    public func shutDownForApplicationTermination() {
        defer { disconnect() }
        guard let owned else { return }
        self.owned = nil
        let delivered = canAddressOwnedEmulatorBySerial(owned)
            ? AndroidDebugBridge(sdk: sdk!, serial: owned.emulator.adbSerial).killEmulatorBlocking()
            : false
        if !delivered {
            Self.terminate(owned)
        }
    }

    /// Last-resort stop: the `emulator` launcher and the VM it spawned are separate processes,
    /// so signal both — the VM only while discovery still maps its pid to our AVD.
    private nonisolated static func terminate(_ owned: OwnedEmulator, signal: Int32 = SIGTERM) {
        if owned.process.isRunning { owned.process.terminate() }
        let pid = owned.emulator.pid
        if kill(pid, 0) == 0,
           RunningEmulator.discover().contains(where: { $0.pid == pid && $0.avdID == owned.emulator.avdID }) {
            kill(pid, signal)
        }
    }

    /// Tears down the connection and returns the new generation for a follow-up connect.
    @discardableResult
    private func disconnect() -> Int {
        generation += 1
        heartbeatTask?.cancel()
        heartbeatTask = nil
        inputContinuation?.finish()
        inputContinuation = nil
        inputPumpTask = nil
        // A launch still in flight owns no emulator yet. Cancelling it stops whatever it
        // spawned, so track it until that teardown is done; quit waits for tracked work.
        if case .launching = status, let launch = connectTask {
            Self.track(pid: nil) { await launch.value }
        }
        connectTask?.cancel()
        connectTask = nil
        streamTask?.cancel()
        streamTask = nil
        controller?.close()
        controller = nil
        emulator = nil
        frame = nil
        framesPerSecond = 0
        return generation
    }

    private func isOwnedEmulatorAlive(_ owned: OwnedEmulator) -> Bool {
        kill(owned.emulator.pid, 0) == 0
    }

    /// `adb emu kill` addresses a console port, which a different emulator may have taken
    /// over if ours died. Only use it while that port still belongs to our process.
    private func canAddressOwnedEmulatorBySerial(_ owned: OwnedEmulator) -> Bool {
        guard sdk != nil, isOwnedEmulatorAlive(owned) else { return false }
        return RunningEmulator.discover().contains {
            $0.pid == owned.emulator.pid && $0.consolePort == owned.emulator.consolePort
        }
    }

    /// Starts shutting down the emulator this pane booted, if any. The emulator stays
    /// unattachable until the process is gone; see `pendingShutdownTasks`.
    private func shutDownOwnedEmulator() {
        guard let owned else { return }
        self.owned = nil
        let bridge = canAddressOwnedEmulatorBySerial(owned)
            ? sdk.map { AndroidDebugBridge(sdk: $0, serial: owned.emulator.adbSerial) }
            : nil
        Self.beginShutdown(of: owned, using: bridge)
    }

    /// Quit-time entry point: begins the shutdown without blocking, so the app can await
    /// `pendingShutdownTasks` in its terminate-later phase.
    public func beginApplicationTerminationShutdown() {
        shutDownOwnedEmulator()
        disconnect()
    }

    // MARK: Pending shutdowns

    /// Upper bound for one shutdown: `adb emu kill`, the exit wait, then SIGKILL.
    public static let shutdownBudget: Duration = .seconds(10)

    private struct PendingShutdown: Sendable {
        /// Nil while the emulator's pid is not known yet (a launch being cancelled).
        let pid: Int32?
        let task: Task<Void, Never>
    }

    /// Shutdowns in flight across all panes, including panes already closed.
    private nonisolated static let pendingShutdowns = OSAllocatedUnfairLock(initialState: [UUID: PendingShutdown]())

    /// Every shutdown still running, so quitting can wait for them.
    public static var pendingShutdownTasks: [Task<Void, Never>] {
        pendingShutdowns.withLock { $0.values.map(\.task) }
    }

    public static func isShuttingDown(pid: Int32) -> Bool {
        pendingShutdowns.withLock { $0.values.contains { $0.pid == pid } }
    }

    @discardableResult
    private nonisolated static func beginShutdown(
        of owned: OwnedEmulator,
        using bridge: AndroidDebugBridge?
    ) -> Task<Void, Never> {
        track(pid: owned.emulator.pid) {
            if let bridge {
                if (try? await bridge.killEmulator(timeout: .seconds(5))) == nil { terminate(owned) }
            } else {
                terminate(owned)
            }
            // Hold the "shutting down" mark until the process is gone; a VM that ignores
            // SIGTERM for three seconds is killed.
            if await !waitForExit(of: owned.emulator.pid, for: .seconds(3)) {
                terminate(owned, signal: SIGKILL)
                _ = await waitForExit(of: owned.emulator.pid, for: .seconds(1))
            }
        }
    }

    /// Runs `work` as a tracked shutdown. The task removes itself on completion; creating it
    /// under the lock guarantees the entry exists before that removal can run.
    @discardableResult
    private nonisolated static func track(
        pid: Int32?,
        _ work: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never> {
        let key = UUID()
        return pendingShutdowns.withLock { pending in
            let task = Task.detached {
                await work()
                pendingShutdowns.withLock { $0[key] = nil }
            }
            pending[key] = PendingShutdown(pid: pid, task: task)
            return task
        }
    }

    private nonisolated static func waitForExit(of pid: Int32, for duration: Duration) async -> Bool {
        let deadline = ContinuousClock.now + duration
        while kill(pid, 0) == 0 {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }
}
