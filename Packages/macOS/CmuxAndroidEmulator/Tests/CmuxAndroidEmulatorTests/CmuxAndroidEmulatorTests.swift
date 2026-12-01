import Foundation
import NIOCore
import Testing
@testable import CmuxAndroidEmulator

@Suite struct GRPCFramingTests {
    @Test func roundTripsSingleMessage() throws {
        var buffer = ByteBuffer()
        GRPCMessageFraming.writeMessage([1, 2, 3], into: &buffer)
        var deframer = GRPCMessageFraming.Deframer(maxMessageBytes: 1024)
        deframer.append(buffer)
        #expect(try deframer.nextMessage() == [1, 2, 3])
        #expect(try deframer.nextMessage() == nil)
    }

    @Test func reassemblesMessagesSplitAcrossDataFrames() throws {
        var whole = ByteBuffer()
        GRPCMessageFraming.writeMessage(Array(repeating: 7, count: 300), into: &whole)
        GRPCMessageFraming.writeMessage([9], into: &whole)
        var deframer = GRPCMessageFraming.Deframer(maxMessageBytes: 1024)
        var received: [[UInt8]] = []
        while whole.readableBytes > 0 {
            let chunk = whole.readSlice(length: min(37, whole.readableBytes))!
            deframer.append(chunk)
            while let message = try deframer.nextMessage() { received.append(message) }
        }
        #expect(received.count == 2)
        #expect(received[0].count == 300)
        #expect(received[1] == [9])
    }

    @Test func rejectsOversizedMessages() {
        var buffer = ByteBuffer()
        GRPCMessageFraming.writeMessage(Array(repeating: 0, count: 64), into: &buffer)
        var deframer = GRPCMessageFraming.Deframer(maxMessageBytes: 32)
        deframer.append(buffer)
        #expect(throws: EmulatorGRPCError.self) { try deframer.nextMessage() }
    }
}

@Suite struct DiscoveryTests {
    let androidStudioDiscoveryFile = """
    emulator.build=15917651
    avd.id=Proxy_9
    port.serial=5554
    port.adb=5555
    avd.name=Proxy 9
    grpc.port=8554
    grpc.token=secret-token
    """

    @Test func parsesTokenedDiscoveryFile() throws {
        let emulator = try #require(RunningEmulator.parse(discoveryFile: androidStudioDiscoveryFile, pid: 42))
        #expect(emulator.avdID == "Proxy_9")
        #expect(emulator.avdName == "Proxy 9")
        #expect(emulator.grpcPort == 8554)
        #expect(emulator.consolePort == 5554)
        #expect(emulator.adbSerial == "emulator-5554")
        #expect(emulator.grpcToken == "secret-token")
    }

    @Test func ignoresEmulatorWithoutGRPC() {
        #expect(RunningEmulator.parse(discoveryFile: "avd.id=X\nport.serial=5556\n", pid: 1) == nil)
    }

    @Test func discoverSkipsDeadProcesses() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "cmux-android-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try androidStudioDiscoveryFile.write(to: dir.appending(path: "pid_100.ini"), atomically: true, encoding: .utf8)
        try androidStudioDiscoveryFile.write(to: dir.appending(path: "pid_200.ini"), atomically: true, encoding: .utf8)
        let found = RunningEmulator.discover(directories: [dir], isAlive: { $0 == 200 })
        #expect(found.map(\.pid) == [200])
    }

    @Test func apiLevelFromSystemImage() {
        #expect(AndroidVirtualDevice.apiLevel(fromSystemImagePath: "system-images/android-37.1/google_apis/arm64-v8a/") == "37.1")
        #expect(AndroidVirtualDevice.apiLevel(fromSystemImagePath: "nothing/here") == nil)
    }
}

@Suite struct LauncherTests {
    @Test func picksFirstFreeEvenConsolePortPair() {
        let port = AndroidEmulatorLauncher.chooseConsolePort(taken: [5554, 5555], isFree: { $0 != 5557 })
        #expect(port == 5558)
    }

    @Test func headlessArgumentsUseGRPCToken() {
        let args = AndroidEmulatorLauncher.arguments(
            avdID: "Pixel_10_Pro", consolePort: 5556, grpcPort: 8556,
            options: .init(readOnly: true, dnsServers: ["10.0.0.2", "8.8.8.8"])
        )
        #expect(args.starts(with: ["-avd", "Pixel_10_Pro", "-no-window"]))
        #expect(args.contains("-grpc-use-token"))
        #expect(args.contains("-read-only"))
        #expect(args.contains("-dns-server"))
        #expect(args.firstIndex(of: "-dns-server").map { args[$0 + 1] } == "10.0.0.2,8.8.8.8")
    }

    @Test func launchesWithIdleShutdownSoOrphansExit() {
        let args = AndroidEmulatorLauncher.arguments(avdID: "A", consolePort: 5556, grpcPort: 8556, options: .init())
        #expect(args.suffix(2) == ["-idle-grpc-timeout", "300"])
        let noIdle = AndroidEmulatorLauncher.arguments(avdID: "A", consolePort: 5556, grpcPort: 8556, options: .init(idleTimeoutSeconds: nil))
        #expect(!noIdle.contains("-idle-grpc-timeout"))
    }

    @Test func heartbeatStaysWellInsideIdleTimeout() {
        #expect(AndroidEmulatorLauncher.heartbeatInterval * 3 < .seconds(AndroidEmulatorLauncher.defaultIdleTimeoutSeconds))
    }
}

@Suite struct KeyTests {
    @Test func acceptsAliases() {
        #expect(AndroidEmulatorKey(name: "back") == .back)
        #expect(AndroidEmulatorKey(name: "GoHome") == .home)
        #expect(AndroidEmulatorKey(name: "overview") == .recents)
        #expect(AndroidEmulatorKey(name: "return") == .enter)
        #expect(AndroidEmulatorKey(name: "nope") == nil)
    }
}

@Suite struct ViewportTests {
    @Test func mapsAspectFitPointsToDevicePixels() throws {
        let viewport = AndroidEmulatorViewport(deviceSize: CGSize(width: 1000, height: 2000), viewSize: CGSize(width: 600, height: 600))
        // Drawn 300x600 centered: x origin 150. View origin is top-left.
        #expect(viewport.devicePoint(forViewPoint: CGPoint(x: 150, y: 0)) == CGPoint(x: 0, y: 0))
        #expect(viewport.devicePoint(forViewPoint: CGPoint(x: 300, y: 300)) == CGPoint(x: 500, y: 1000))
        #expect(viewport.devicePoint(forViewPoint: CGPoint(x: 100, y: 300)) == nil)
    }
}

/// Talks to a real emulator. Run with `CMUX_ANDROID_LIVE_GRPC_PORT=<port> swift test`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CMUX_ANDROID_LIVE_GRPC_PORT"] != nil))
struct LiveEmulatorTests {
    func connect() async throws -> AndroidEmulatorController {
        let port = Int(ProcessInfo.processInfo.environment["CMUX_ANDROID_LIVE_GRPC_PORT"]!)!
        let emulator = try #require(RunningEmulator.discover().first { $0.grpcPort == port })
        return try await AndroidEmulatorController.connect(to: emulator)
    }

    @Test func reportsBootedAndDisplaySize() async throws {
        let controller = try await connect()
        defer { controller.close() }
        #expect(try await controller.isBooted())
        let size = try await controller.displaySize()
        #expect(size.width > 0 && size.height > size.width)
    }

    @Test func streamsScaledFrames() async throws {
        let controller = try await connect()
        defer { controller.close() }
        let counter = FrameCounter()
        let clock = ContinuousClock()
        let start = clock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                // The emulator scales only when both dimensions are given; it fits the display inside them.
                try await controller.streamFrames(fitting: CGSize(width: 540, height: 1205)) { frame in
                    #expect(frame.width <= 540 && frame.height <= 1205)
                    #expect(frame.width >= 530 || frame.height >= 1195)
                    #expect(frame.makeCGImage() != nil)
                    await counter.increment()
                }
            }
            group.addTask { try await Task.sleep(for: .seconds(2)) }
            try await group.next()
            group.cancelAll()
        }
        let frames = await counter.count
        print("streamed \(frames) frames in \(clock.now - start)")
        #expect(frames >= 2)
    }

    @Test func homeKeyAndScreenshot() async throws {
        let controller = try await connect()
        defer { controller.close() }
        try await controller.press(.home)
        let png = try await controller.screenshotPNG()
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }

    @Test func uiHierarchyViaADB() async throws {
        let controller = try await connect()
        defer { controller.close() }
        let sdk = try #require(AndroidSDK.locate())
        let xml = try await AndroidDebugBridge(sdk: sdk, serial: controller.emulator.adbSerial).uiHierarchyXML()
        #expect(xml.contains("<hierarchy"))
    }
}

actor FrameCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

@Suite struct ReviewRegressionTests {
    /// A fake SDK whose `adb` hangs, to prove the timeout terminates it instead of waiting forever.
    func hangingSDK() throws -> (AndroidSDK, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "cmux-fake-sdk-\(UUID().uuidString)")
        let tools = root.appending(path: "platform-tools")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let adb = tools.appending(path: "adb")
        try "#!/bin/sh\nexec sleep 30\n".write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
        return (AndroidSDK(root: root), root)
    }

    @Test func adbTimeoutTerminatesAHungChild() async throws {
        let (sdk, root) = try hangingSDK()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: AndroidDebugBridge.CommandError.self) {
            _ = try await AndroidDebugBridge(sdk: sdk, serial: "emulator-5554").run(["shell", "true"], timeout: .milliseconds(300))
        }
        #expect(clock.now - start < .seconds(5))
    }

    @Test func blockingKillGivesUpOnAHungAdb() throws {
        let (sdk, root) = try hangingSDK()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date()
        #expect(AndroidDebugBridge(sdk: sdk, serial: "emulator-5554").killEmulatorBlocking(timeout: 0.3) == false)
        #expect(Date().timeIntervalSince(start) < 3)
    }

    @Test func concurrentReservationsNeverShareAPort() async {
        let reservations = PortReservations()
        let picks = await withTaskGroup(of: (Int, Int)?.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    reservations.reserve { reserved in
                        let taken = reserved
                        guard let console = AndroidEmulatorLauncher.chooseConsolePort(taken: taken, isFree: { _ in true }),
                              let grpc = AndroidEmulatorLauncher.chooseGRPCPort(taken: taken.union([console, console + 1]), isFree: { _ in true })
                        else { return nil }
                        return (console, grpc)
                    }
                }
            }
            var all: [(Int, Int)] = []
            for await pick in group { if let pick { all.append(pick) } }
            return all
        }
        #expect(picks.count == 20)
        let ports = picks.flatMap { [$0.0, $0.0 + 1, $0.1] }
        #expect(Set(ports).count == ports.count)
    }
}
