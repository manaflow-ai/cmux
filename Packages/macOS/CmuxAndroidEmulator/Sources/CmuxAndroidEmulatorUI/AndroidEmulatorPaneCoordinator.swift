import CmuxAndroidEmulator
import CoreGraphics
import Foundation
import Observation

/// Main-actor model for one Android Emulator pane: device selection, the gRPC session,
/// the live frame, and the input/agent operations routed to it.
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

    public private(set) var status: Status = .choosingDevice
    public private(set) var availableDevices: [AndroidVirtualDevice] = []
    public private(set) var runningEmulators: [RunningEmulator] = []
    /// The emulator this pane renders, once connected.
    public private(set) var emulator: RunningEmulator?
    public private(set) var deviceSize: CGSize = .zero
    public private(set) var frame: CGImage?
    public private(set) var framesPerSecond: Int = 0
    /// True when this pane booted the emulator and therefore shuts it down on close.
    public private(set) var ownsEmulator = false

    /// The AVD to restore or boot, remembered for session persistence.
    public private(set) var preferredAVDID: String?

    public var displayName: String {
        emulator?.avdName ?? availableDevices.first { $0.id == preferredAVDID }?.displayName ?? preferredAVDID ?? ""
    }

    @ObservationIgnored private let sdk: AndroidSDK?
    @ObservationIgnored private var controller: AndroidEmulatorController?
    @ObservationIgnored private var launchedProcess: Process?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var requestedStreamSize: CGSize = .zero
    @ObservationIgnored private var frameTimes: [ContinuousClock.Instant] = []
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var isVisible = false

    public init(sdk: AndroidSDK? = AndroidSDK.locate(), preferredAVDID: String? = nil, bootIfNeeded: Bool = true) {
        self.sdk = sdk
        self.preferredAVDID = preferredAVDID
        refreshDevices()
        if let preferredAVDID {
            if let running = runningEmulators.first(where: { $0.avdID == preferredAVDID }) {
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
        runningEmulators = RunningEmulator.discover()
    }

    /// Attaches to an already-running instance of the AVD, or boots it headless.
    public func start(avdID: String) {
        refreshDevices()
        preferredAVDID = avdID
        if let running = runningEmulators.first(where: { $0.avdID == avdID }) {
            attach(to: running)
            return
        }
        guard let sdk else {
            status = .failed(message: OperationError.sdkNotFound.description)
            return
        }
        let name = availableDevices.first { $0.id == avdID }?.displayName ?? avdID
        disconnect()
        status = .launching(deviceName: name)
        connectTask = Task { [weak self] in
            do {
                let (process, emulator) = try await AndroidEmulatorLauncher(sdk: sdk).launch(avdID: avdID)
                guard let self, !Task.isCancelled else {
                    process.terminate()
                    return
                }
                self.launchedProcess = process
                self.ownsEmulator = true
                await self.connect(to: emulator)
            } catch {
                self?.fail(error)
            }
        }
    }

    /// Mirrors an emulator that is already running (for example Android Studio's).
    public func attach(to running: RunningEmulator) {
        disconnect()
        preferredAVDID = running.avdID
        ownsEmulator = false
        status = .booting(deviceName: running.avdName)
        connectTask = Task { [weak self] in
            await self?.connect(to: running)
        }
    }

    private func connect(to running: RunningEmulator) async {
        status = .booting(deviceName: running.avdName)
        do {
            let controller = try await AndroidEmulatorController.connect(to: running)
            guard !Task.isCancelled else {
                controller.close()
                return
            }
            self.controller = controller
            emulator = running
            try await controller.waitUntilBooted()
            deviceSize = try await controller.displaySize()
            status = .streaming
            startHeartbeat(controller)
            restartStream()
        } catch is CancellationError {
            return
        } catch {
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

    private func fail(_ error: any Error) {
        status = .failed(message: String(describing: error))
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
        streamTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await controller.streamFrames(fitting: size) { @Sendable [weak self] frame in
                        await self?.present(frame)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard controller.isConnected else {
                        self?.fail(error)
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    private func present(_ newFrame: AndroidEmulatorFrame) {
        frame = newFrame.makeCGImage()
        let now = ContinuousClock.now
        frameTimes.append(now)
        frameTimes.removeAll { now - $0 > .seconds(1) }
        framesPerSecond = frameTimes.count
    }

    // MARK: Input (pane UI and agents)

    private func requireController() throws -> AndroidEmulatorController {
        guard let controller, status == .streaming else { throw OperationError.notConnected }
        return controller
    }

    public func touch(at point: CGPoint, pressed: Bool) {
        guard let controller = try? requireController() else { return }
        Task { try? await controller.touch(x: Int(point.x), y: Int(point.y), pressed: pressed) }
    }

    public func typeFromKeyboard(_ text: String) {
        guard let controller = try? requireController() else { return }
        Task { try? await controller.type(text) }
    }

    public func pressFromKeyboard(_ key: AndroidEmulatorKey) {
        guard let controller = try? requireController() else { return }
        Task { try? await controller.press(key) }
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

    public func screenshotPNG() async throws -> Data {
        try await requireController().screenshotPNG()
    }

    private func adb() throws -> AndroidDebugBridge {
        guard let sdk else { throw OperationError.sdkNotFound }
        guard let emulator, status == .streaming else { throw OperationError.notConnected }
        return AndroidDebugBridge(sdk: sdk, serial: emulator.adbSerial)
    }

    public func uiHierarchyXML() async throws -> String {
        try await adb().uiHierarchyXML()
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
        guard ownsEmulator else { return }
        ownsEmulator = false
        let process = launchedProcess
        launchedProcess = nil
        let delivered: Bool
        if let sdk, let emulator {
            delivered = AndroidDebugBridge(sdk: sdk, serial: emulator.adbSerial).killEmulatorBlocking()
        } else {
            delivered = false
        }
        if !delivered, let process, process.isRunning {
            process.terminate()
        }
    }

    private func disconnect() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        connectTask?.cancel()
        connectTask = nil
        streamTask?.cancel()
        streamTask = nil
        controller?.close()
        controller = nil
        emulator = nil
        frame = nil
        framesPerSecond = 0
    }

    private func shutDownOwnedEmulator() {
        guard ownsEmulator else { return }
        ownsEmulator = false
        let process = launchedProcess
        launchedProcess = nil
        if let sdk, let emulator {
            let bridge = AndroidDebugBridge(sdk: sdk, serial: emulator.adbSerial)
            Task.detached {
                if (try? await bridge.killEmulator()) == nil {
                    process?.terminate()
                }
            }
        } else {
            process?.terminate()
        }
    }
}
