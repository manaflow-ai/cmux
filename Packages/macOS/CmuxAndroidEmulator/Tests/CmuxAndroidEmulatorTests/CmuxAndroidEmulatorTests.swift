import Darwin
import Foundation
import NIOCore
import NIOHPACK
import SwiftProtobuf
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
        try #require(received.count == 2)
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

    @Test func headlessArgumentsUseGRPCToken() throws {
        let args = AndroidEmulatorLauncher.arguments(
            avdID: "Pixel_10_Pro", consolePort: 5556, grpcPort: 8556,
            options: .init(readOnly: true, dnsServers: ["10.0.0.2", "8.8.8.8"])
        )
        #expect(args.starts(with: ["-avd", "Pixel_10_Pro", "-qt-hide-window", "-gpu", "host"]))
        #expect(!args.contains("-no-window"))
        #expect(args.contains("-grpc-use-token"))
        #expect(args.contains("-read-only"))
        let dns = try #require(args.firstIndex(of: "-dns-server"))
        try #require(dns + 1 < args.count, "-dns-server needs a value")
        #expect(args[dns + 1] == "10.0.0.2,8.8.8.8")
    }

    @Test func launchesWithIdleShutdownSoOrphansExit() {
        let args = AndroidEmulatorLauncher.arguments(avdID: "A", consolePort: 5556, grpcPort: 8556, options: .init())
        #expect(args.suffix(2) == ["-idle-grpc-timeout", "300"])
        let noIdle = AndroidEmulatorLauncher.arguments(avdID: "A", consolePort: 5556, grpcPort: 8556, options: .init(idleTimeoutSeconds: nil))
        #expect(!noIdle.contains("-idle-grpc-timeout"))
    }

    @Test func cleanupWaitKillsAChildThatIgnoresSIGTERM() async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "trap '' TERM; while :; do sleep 0.05; done"]
        try child.run()
        defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
        try await Task.sleep(for: .milliseconds(200))  // let the trap install
        kill(child.processIdentifier, SIGTERM)
        await AndroidEmulatorLauncher.waitForExit(of: [child.processIdentifier], grace: .milliseconds(300))
        child.waitUntilExit()
        #expect(child.terminationReason == .uncaughtSignal)
        #expect(child.terminationStatus == SIGKILL)
    }

    @Test func heartbeatStaysWellInsideIdleTimeout() {
        #expect(AndroidEmulatorLauncher.heartbeatInterval * 3 < .seconds(AndroidEmulatorLauncher.defaultIdleTimeoutSeconds))
    }
}

@Suite struct FrameGeometryTests {
    @Test func rejectsGeometryThatOverflowsOrIsEmpty() {
        #expect(AndroidEmulatorFrame.byteCount(width: 1080, height: 2400) == 1080 * 2400 * 4)
        #expect(AndroidEmulatorFrame.byteCount(width: 0, height: 2400) == nil)
        #expect(AndroidEmulatorFrame.byteCount(width: Int.max / 2, height: 3) == nil)
        #expect(AndroidEmulatorFrame.byteCount(width: Int.max / 8, height: 1 << 20) == nil)
        let huge = AndroidEmulatorFrame(width: Int.max / 2, height: 3, pixels: Data(count: 16), sequence: 0)
        #expect(huge.makeCGImage() == nil)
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
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CMUX_ANDROID_LIVE_GRPC_PORT"] != nil))
struct LiveEmulatorTests {
    func connect() async throws -> AndroidEmulatorController {
        let port = try #require(
            ProcessInfo.processInfo.environment["CMUX_ANDROID_LIVE_GRPC_PORT"].flatMap(Int.init),
            "CMUX_ANDROID_LIVE_GRPC_PORT must be an integer port"
        )
        let emulator = try #require(RunningEmulator.discover().first { $0.grpcPort == port })
        return try await AndroidEmulatorController.connect(to: emulator)
    }

    @Test func reportsBootedAndDisplaySize() async throws {
        let controller = try await connect()
        defer { controller.close() }
        #expect(try await controller.isBooted())
        let size = try await controller.displaySize()
        // Either orientation: the guest may be rotated.
        #expect(size.width > 0 && size.height > 0)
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

    /// Compares frame delivery for both transports while the launcher drawer is swiped open
    /// and closed, so frames keep changing. Prints fps and emulator-to-client latency.
    @Test(arguments: [AndroidEmulatorController.FrameTransport.grpc, .sharedMemory])
    func measuresStreamingThroughput(transport: AndroidEmulatorController.FrameTransport) async throws {
        let controller = try await connect()
        defer { controller.close() }
        let size = try await controller.displaySize()
        let box = CGSize(width: 720, height: (720 * size.height / size.width).rounded())
        let stats = FrameStats()
        try await controller.press(.home)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await controller.streamFrames(fitting: box, transport: transport) { frame in
                    await stats.record(frame)
                }
            }
            group.addTask {
                for _ in 0..<4 {
                    try await controller.swipe(from: CGPoint(x: size.width / 2, y: size.height * 0.85), to: CGPoint(x: size.width / 2, y: size.height * 0.2), durationMilliseconds: 350)
                    try await Task.sleep(for: .milliseconds(250))
                    try await controller.press(.home)
                    try await Task.sleep(for: .milliseconds(400))
                }
            }
            // The gesture task finishes first; the stream runs until cancelled.
            try await group.next()
            group.cancelAll()
        }
        let report = await stats.report()
        print("[\(transport)] \(report)")
        #expect(await stats.count > 10)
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

actor FrameStats {
    private(set) var count = 0
    private var first: ContinuousClock.Instant?
    private var last: ContinuousClock.Instant?
    private var latenciesMs: [Double] = []
    private var nonBlank = 0
    private var shared = 0
    private var gaps: [Double] = []

    func record(_ frame: AndroidEmulatorFrame) {
        let now = ContinuousClock.now
        if let last { gaps.append(Double((now - last).components.attoseconds) / 1e15 + Double((now - last).components.seconds) * 1000) }
        if first == nil { first = now }
        last = now
        count += 1
        if frame.viaSharedMemory { shared += 1 }
        if frame.pixels.contains(where: { $0 != 0 }) { nonBlank += 1 }
        if frame.timestampMicroseconds > 0 {
            let wallUs = Date().timeIntervalSince1970 * 1_000_000
            latenciesMs.append((wallUs - Double(frame.timestampMicroseconds)) / 1000)
        }
    }

    func report() -> String {
        guard count > 1 else { return "\(count) frames" }
        func p(_ values: [Double], _ q: Double) -> Double {
            let sorted = values.sorted()
            return sorted.isEmpty ? .nan : sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
        }
        // Fastest sustained rate: frames arriving back-to-back during animation.
        let busy = gaps.filter { $0 < 100 }
        let busyFPS = busy.isEmpty ? 0 : 1000 / (busy.reduce(0, +) / Double(busy.count))
        return String(format: "%d frames (%d via shm), during animation %.0f fps, latency p50 %.1f ms p90 %.1f ms",
                      count, shared, busyFPS, p(latenciesMs, 0.5), p(latenciesMs, 0.9))
    }
}

actor FrameCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

@Suite struct ReviewRegressionTests {
    /// A fake SDK whose `adb` hangs, to prove the timeout terminates it instead of waiting forever.
    func hangingSDK(ignoringTerm: Bool = false) throws -> (AndroidSDK, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "cmux-fake-sdk-\(UUID().uuidString)")
        let tools = root.appending(path: "platform-tools")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let adb = tools.appending(path: "adb")
        let script = ignoringTerm
            ? "#!/bin/sh\ntrap '' TERM\nwhile :; do sleep 1; done\n"
            : "#!/bin/sh\nexec sleep 30\n"
        try script.write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
        return (AndroidSDK(root: root), root)
    }

    @Test func adbTimeoutTerminatesAHungChild() async throws {
        let (sdk, root) = try hangingSDK()
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: AndroidDebugBridge.CommandError.self) {
            _ = try await AndroidDebugBridge(sdk: sdk, serial: "emulator-5554").run(["shell", "true"], timeout: .milliseconds(300))
        }
    }

    @Test func adbTimeoutReturnsEvenWhenChildIgnoresSIGTERM() async throws {
        let (sdk, root) = try hangingSDK(ignoringTerm: true)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: AndroidDebugBridge.CommandError.self) {
            _ = try await AndroidDebugBridge(sdk: sdk, serial: "emulator-5554").run(["shell", "true"], timeout: .milliseconds(300))
        }
        // The SIGKILL escalation runs after a grace period; let it land so the SIGTERM-proof
        // child does not outlive the test.
        try await Task.sleep(for: .seconds(2))
    }

    @Test func blockingKillGivesUpOnAHungAdb() throws {
        let (sdk, root) = try hangingSDK()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(AndroidDebugBridge(sdk: sdk, serial: "emulator-5554").killEmulatorBlocking(timeout: 0.3) == false)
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

@Suite struct UIHierarchyTests {
    // Trimmed from a real Turo dump (tab bar + a non-clickable label inside a clickable row).
    let xml = """
    <?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">\
    <node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="com.relayrides" content-desc="" clickable="false" enabled="true" focused="false" scrollable="false" bounds="[0,0][1280,2856]">\
    <node index="0" text="" resource-id="com.relayrides:id/row" class="android.view.ViewGroup" package="com.relayrides" content-desc="" clickable="true" enabled="true" focused="false" scrollable="false" bounds="[48,1329][1232,1401]">\
    <node index="0" text="Account" resource-id="" class="android.widget.TextView" package="com.relayrides" content-desc="" clickable="false" enabled="true" focused="false" scrollable="false" bounds="[156,1332][342,1398]" />\
    </node>\
    <node index="1" text="" resource-id="" class="android.widget.FrameLayout" package="com.relayrides" content-desc="Search" clickable="true" enabled="true" focused="false" scrollable="false" bounds="[0,2616][256,2784]" />\
    <node index="2" text="Search anywhere" resource-id="com.relayrides:id/search_field" class="android.widget.EditText" package="com.relayrides" content-desc="" clickable="true" enabled="true" focused="false" scrollable="false" bounds="[24,200][1256,300]" />\
    <node index="3" text="Trips" resource-id="" class="android.widget.TextView" package="com.relayrides" content-desc="" clickable="false" enabled="true" focused="false" scrollable="false" bounds="[603,2715][676,2753]" />\
    <node index="4" text="Trips" resource-id="" class="android.widget.FrameLayout" package="com.relayrides" content-desc="" clickable="true" enabled="true" focused="false" scrollable="false" bounds="[512,2616][768,2784]" />\
    </node></hierarchy>
    """

    @Test func compactLineKeepsMultilineLabelsOnOneLine() throws {
        let tree = try AndroidUIHierarchy(xml: """
        <hierarchy rotation="0"><node index="0" text="Line one&#13;Line two&#10;three" resource-id="" class="android.widget.TextView" package="p" content-desc="" clickable="true" enabled="true" focused="false" scrollable="false" bounds="[0,0][10,10]" /></hierarchy>
        """)
        let line = tree.compactDescription()
        #expect(line.split(whereSeparator: { $0.isNewline }).count == 1)
        #expect(line.contains("\"Line one Line two three\""))
        #expect(tree.elements.first?.text == "Line one\rLine two\nthree")
    }

    @Test func parsesBoundsDepthAndFlags() throws {
        let tree = try AndroidUIHierarchy(xml: xml)
        #expect(tree.elements.count == 7)
        let account = try #require(tree.elements.first { $0.text == "Account" })
        #expect(account.depth == 2)
        #expect(account.bounds == CGRect(x: 156, y: 1332, width: 186, height: 66))
        #expect(account.center == CGPoint(x: 249, y: 1365))
    }

    @Test func compactViewIsOneReadableLinePerElement() throws {
        let lines = try AndroidUIHierarchy(xml: xml).compactDescription().split(separator: "\n")
        #expect(lines.count == 6)
        #expect(lines.contains { $0.contains("\"Search\" FrameLayout [clickable] center=128,2700") })
        #expect(lines.contains { $0.contains("id=search_field") })
    }

    @Test func exactMatchBeatsPrefixAndPrefersClickable() throws {
        let tree = try AndroidUIHierarchy(xml: xml)
        // "Search" exactly matches the tab's content-desc; "Search anywhere" is only a prefix match.
        #expect(try tree.match(text: "search").element.contentDescription == "Search")
        // Two exact "Trips": the clickable tab wins over its label.
        let trips = try tree.match(text: "Trips")
        #expect(trips.element.isClickable)
        #expect(trips.matchCount == 2)
        #expect(try tree.match(text: "search_field").element.className.hasSuffix("EditText"))
        #expect(throws: AndroidUIHierarchy.MatchError.self) { try tree.match(text: "Checkout") }
    }

    @Test func hitTestReturnsDeepestInterestingElement() throws {
        let tree = try AndroidUIHierarchy(xml: xml)
        #expect(tree.element(at: CGPoint(x: 200, y: 1360))?.text == "Account")
        #expect(tree.element(at: CGPoint(x: 100, y: 1340))?.shortResourceID == "row")
    }

    @Test func blankQueryMatchesNothing() throws {
        let tree = try AndroidUIHierarchy(xml: xml)
        #expect(throws: AndroidUIHierarchy.MatchError.self) { try tree.match(text: "   ") }
    }
}

@Suite struct ReviewFollowUpTests {
    @Test func missingAVDIDNeverMatchesARealAVD() throws {
        let emulator = try #require(RunningEmulator.parse(
            discoveryFile: "grpc.port=8554\nport.serial=5554\navd.name=Pixel_9\n", pid: 42
        ))
        #expect(emulator.avdName == "Pixel_9")
        #expect(emulator.avdID != "Pixel_9")
        #expect(emulator.avdID.contains(":"))
        #expect(!emulator.hasKnownAVD)
        // Restore and open match by ID; the placeholder must never match, even itself.
        #expect(RunningEmulator.instance(of: emulator.avdID, in: [emulator]) == nil)
        #expect(RunningEmulator.instance(of: "Pixel_9", in: [emulator]) == nil)
        let known = try #require(RunningEmulator.parse(
            discoveryFile: "grpc.port=8556\nport.serial=5556\navd.id=Pixel_9\n", pid: 43
        ))
        #expect(RunningEmulator.instance(of: "Pixel_9", in: [emulator, known]) == known)
    }

    @Test func discoveryRejectsInvalidPidsAndPorts() {
        func parse(pid: Int32, grpc: Int, console: Int) -> RunningEmulator? {
            RunningEmulator.parse(discoveryFile: "avd.id=X\ngrpc.port=\(grpc)\nport.serial=\(console)\n", pid: pid)
        }
        #expect(parse(pid: 10, grpc: 8554, console: 5554) != nil)
        #expect(parse(pid: 0, grpc: 8554, console: 5554) == nil)
        #expect(parse(pid: -1, grpc: 8554, console: 5554) == nil)
        #expect(parse(pid: 10, grpc: 0, console: 5554) == nil)
        #expect(parse(pid: 10, grpc: 8554, console: Int.max) == nil)
    }

    @Test func avdHomeFollowsEmulatorPrecedence() {
        let home = URL(fileURLWithPath: "/home/u")
        func dir(_ env: [String: String]) -> String {
            AndroidVirtualDevice.avdHomeDirectory(environment: env, homeDirectory: home).path
        }
        #expect(dir([:]) == "/home/u/.android/avd")
        #expect(dir(["ANDROID_SDK_HOME": "/sdk"]) == "/sdk/.android/avd")
        #expect(dir(["ANDROID_SDK_HOME": "/sdk", "ANDROID_USER_HOME": "/user"]) == "/user/avd")
        #expect(dir(["ANDROID_USER_HOME": "/user", "ANDROID_AVD_HOME": "/avd"]) == "/avd")
    }

    @Test func sdkRequiresBothEmulatorAndAdb() {
        let home = URL(fileURLWithPath: "/home/u")
        let env = ["ANDROID_HOME": "/sdk"]
        #expect(AndroidSDK.locate(environment: env, homeDirectory: home, fileExists: { $0 == "/sdk/emulator/emulator" }) == nil)
        #expect(AndroidSDK.locate(
            environment: env, homeDirectory: home,
            fileExists: { $0 == "/sdk/emulator/emulator" || $0 == "/sdk/platform-tools/adb" }
        ) != nil)
    }
}

@Suite struct GRPCTrailersTests {
    @Test func statusInInitialHeadersDoesNotCountAsTrailers() throws {
        var trailers = GRPCTrailers()
        try trailers.absorb(HPACKHeaders([(":status", "200"), ("grpc-status", "0")]), endStream: false)
        #expect(throws: EmulatorGRPCError.self) { try trailers.check(method: "m") }
    }

    @Test func acceptsTrailersOnlyError() throws {
        var trailers = GRPCTrailers()
        try trailers.absorb(HPACKHeaders([(":status", "200"), ("grpc-status", "5"), ("grpc-message", "nope")]), endStream: true)
        #expect(throws: EmulatorGRPCError(code: 5, message: "nope")) { try trailers.check(method: "m") }
    }
}

@Suite struct GRPCDeadlineTests {
    /// A loopback listener that accepts connections and never answers, like a hung emulator.
    final class SilentServer {
        let fd: Int32
        let port: Int
        init() throws {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = 0
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard bound == 0, listen(fd, 4) == 0 else { throw EmulatorGRPCError(code: -1, message: "bind failed") }
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            self.fd = fd
            port = Int(UInt16(bigEndian: address.sin_port))
        }
        deinit { close(fd) }
    }

    @Test func unaryCallFailsWithDeadlineWhenTheServerNeverAnswers() async throws {
        let server = try SilentServer()
        let channel = try await EmulatorGRPCChannel.connect(port: server.port)
        defer { channel.close() }
        do {
            let _: Android_Emulation_Control_EmulatorStatus = try await channel.unary(
                "getStatus", Google_Protobuf_Empty(), timeout: .milliseconds(300)
            )
            Issue.record("expected a deadline error")
        } catch let error as EmulatorGRPCError {
            #expect(error.code == EmulatorGRPCError.deadlineExceeded)
        }
    }
}
