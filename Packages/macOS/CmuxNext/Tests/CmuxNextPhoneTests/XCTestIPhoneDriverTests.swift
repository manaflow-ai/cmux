import Darwin
import Foundation
import Testing
@testable import CmuxNextPhone

/// The xctest driver's Mac side at its real boundaries: usbmuxd's wire format against a fake usbmuxd on a Unix
/// socket, the runner protocol against a fake runner on a TCP port, devicectl's details, and the setup sentences.
/// What only a phone proves (event synthesis, screenshots, the tree) is in
/// cmux-next-ios/PhoneDriverRunner/README.md, measured on the foldable.
@Suite struct UsbmuxPacketTests {
    @Test func aPacketHasTheLittleEndianHeaderAndAPlistBody() throws {
        let data = try UsbmuxPacket.encode(UsbmuxPacket.listMessage(), tag: 7)
        let header = [UInt8](data.prefix(16))
        let length = UInt32(header[0]) | UInt32(header[1]) << 8 | UInt32(header[2]) << 16 | UInt32(header[3]) << 24
        #expect(Int(length) == data.count)
        #expect(header[4...7] == [1, 0, 0, 0])   // version 1
        #expect(header[8...11] == [8, 0, 0, 0])  // plist
        #expect(header[12...15] == [7, 0, 0, 0]) // tag
        let body = try UsbmuxPacket.decodeBody(data.dropFirst(16))
        #expect(body["MessageType"] as? String == "ListDevices")
        #expect(UsbmuxPacket.length(ofHeader: data.prefix(16)) == data.count)
    }

    @Test func connectSendsThePortInNetworkOrder() {
        let message = UsbmuxPacket.connectMessage(deviceID: 8, port: 47_391)
        #expect(message["MessageType"] as? String == "Connect")
        #expect(message["DeviceID"] as? Int == 8)
        // 47391 = 0xB91F; usbmuxd reads the field as the port's bytes swapped: 0x1FB9.
        #expect(message["PortNumber"] as? Int == 0x1FB9)
    }

    @Test func aHeaderThatIsNotAPlistPacketIsRefused() {
        var header = Data(count: 16)
        header[0] = 32
        header[8] = 1 // binary protocol, not plist
        #expect(UsbmuxPacket.length(ofHeader: header) == nil)
        #expect(UsbmuxPacket.length(ofHeader: Data([1, 2])) == nil)
    }

    @Test func theDeviceListMatchesUDIDsWithOrWithoutTheirDash() {
        let devices = UsbmuxPacket.devices(in: ["DeviceList": [
            ["DeviceID": 8, "Properties": ["SerialNumber": "00008140001E3C840E8B001C", "ConnectionType": "USB"]],
            ["DeviceID": 9, "Properties": ["SerialNumber": "00008160-001074203A080036", "ConnectionType": "Network"]],
            ["Properties": ["SerialNumber": "no-id"]],
        ]])
        #expect(devices.count == 2)
        #expect(devices[0].matches("00008140-001E3C840E8B001C"))
        #expect(devices[1].matches("00008160001074203a080036"))
        #expect(devices[1].connectionType == "Network")
    }
}

@Suite struct UsbmuxClientTests {
    @Test(.timeLimit(.minutes(1))) func listsDevicesAndOpensAPipeThroughAFakeUsbmuxd() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("mux-\(UUID().uuidString.prefix(8)).sock").path
        let server = try FakeUnixServer(path: path)
        defer { server.stop() }
        server.serve { fd in
            // Each connection: one request; Connect then echoes bytes, as a pipe to the phone would.
            guard let request = FakeUnixServer.readPacket(fd) else { return }
            switch request["MessageType"] as? String {
            case "ListDevices":
                FakeUnixServer.writePacket(fd, ["DeviceList": [["DeviceID": 3, "Properties": ["SerialNumber": "AAAA-BBBB", "ConnectionType": "USB"]]]])
            case "Connect":
                let ok = request["DeviceID"] as? Int == 3 && request["PortNumber"] as? Int == Int(UInt16(47_391).bigEndian)
                FakeUnixServer.writePacket(fd, ["MessageType": "Result", "Number": ok ? 0 : 3])
                var byte: UInt8 = 0
                while read(fd, &byte, 1) == 1 { _ = write(fd, &byte, 1) }
            default: break
            }
        }
        let client = UsbmuxClient(socketPath: path)
        let devices = try client.devices()
        #expect(devices == [UsbmuxDevice(deviceID: 3, udid: "AAAA-BBBB", connectionType: "USB")])
        let pipe = try client.connect(deviceID: 3, port: 47_391)
        try pipe.write(Data("ping".utf8))
        #expect(try pipe.read(exactly: 4) == Data("ping".utf8))
        pipe.close()
        #expect(throws: UsbmuxError.refused(3)) { try client.connect(deviceID: 4, port: 47_391) }
    }
}

@Suite struct PhoneDriverWireTests {
    @Test func aFrameIsABigEndianLengthAndJSON() throws {
        let frame = try PhoneDriverWire.frame(["cmd": "tap", "x": 10, "y": 20])
        let length = frame.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        #expect(length == frame.count - 4)
        let json = try JSONSerialization.jsonObject(with: frame.dropFirst(4)) as? [String: Any]
        #expect(json?["cmd"] as? String == "tap")
    }

    @Test func inputsBecomeRunnerRequestsAndTheRestAreUnsupported() throws {
        let swipe = try #require(PhoneDriverWire.request(for: .swipe(from: PhonePoint(x: 1, y: 2), to: PhonePoint(x: 3, y: 4), seconds: 0.5)))
        #expect(swipe["cmd"] as? String == "swipe")
        #expect(swipe["to_y"] as? Double == 4)
        #expect(PhoneDriverWire.request(for: .text("hi"))?["text"] as? String == "hi")
        #expect(PhoneDriverWire.request(for: .button(.lock))?["button"] as? String == "lock")
        #expect(PhoneDriverWire.request(for: .button(.siri)) == nil)
        #expect(PhoneDriverWire.request(for: .appearance(.dark)) == nil)
        // iPhone Use's inputs reach the runner too (they were missing from this switch after the merge).
        #expect(PhoneDriverWire.request(for: .doubleTap(PhonePoint(x: 5, y: 6)))?["cmd"] as? String == "doubleTap")
        #expect(PhoneDriverWire.request(for: .longPress(PhonePoint(x: 5, y: 6), seconds: 1))?["seconds"] as? Double == 1)
        let drag = try #require(PhoneDriverWire.request(for: .drag(from: PhonePoint(x: 1, y: 2), to: PhonePoint(x: 3, y: 4), seconds: 0.5, hold: 0.2)))
        #expect(drag["cmd"] as? String == "drag" && drag["hold"] as? Double == 0.2)
        let key = try #require(PhoneDriverWire.request(for: .key(.delete, modifiers: [], repeat: 2)))
        #expect(key["key"] as? String == "delete" && key["repeat"] as? Int == 2)
        #expect(PhoneDriverWire.key("a", modifiers: ["command"], repeat: 0)["repeat"] as? Int == 1)
        #expect(PhoneDriverWire.drag(from: PhonePoint(x: 0, y: 0), to: PhonePoint(x: 1, y: 1), seconds: 1, hold: 0.5)["hold"] as? Double == 0.5)
    }

    @Test func aTreeNodeBecomesAPhoneElement() {
        let element = PhoneDriverWire.element([
            "type": "Button", "label": "About", "identifier": "com.apple.settings.general.about",
            "frame": [340, 251.5, 527, 52],
            "children": [["type": "StaticText", "label": "About", "frame": [358, 263, 88, 28]]],
        ])
        #expect(element.role == "Button")
        #expect(element.frame.center == PhonePoint(x: 603.5, y: 277.5))
        #expect(element.flattened.map(\.role) == ["Button", "StaticText"])
        #expect(PhoneDriverWire.element(["frame": [1]]).frame.width == 0)
    }
}

@Suite struct XCTestPhoneStateTests {
    @Test func devicectlDetailsGiveTheTunnelOnlyWhenItIsUp() throws {
        let up = Data("""
        {"result": {"connectionProperties": {"pairingState": "paired", "transportType": "wired", "tunnelState": "connected",
          "tunnelIPAddress": "fd0c:871:d7c3::1"}, "deviceProperties": {"developerModeStatus": "enabled"}}}
        """.utf8)
        #expect(try XCTestPhoneState.parse(devicectlDetails: up)
            == XCTestPhoneState(paired: true, developerMode: true, tunnelAddress: "fd0c:871:d7c3::1", transport: "wired"))
        let down = Data("""
        {"result": {"connectionProperties": {"pairingState": "unpaired", "tunnelState": "disconnected", "tunnelIPAddress": "fd00::1"},
          "deviceProperties": {"developerModeStatus": "disabled"}}}
        """.utf8)
        let state = try XCTestPhoneState.parse(devicectlDetails: down)
        #expect(!state.paired && !state.developerMode && state.tunnelAddress == nil)
        #expect(throws: PhoneError.self) { try XCTestPhoneState.parse(devicectlDetails: Data("[]".utf8)) }
    }

    @Test func aFailedStartNamesTheOneStepToTake() {
        #expect(XCTestSetupStep.step(forStartFailure: "Developer App Certificate is not trusted") == XCTestSetupStep.trustDeveloper)
        #expect(XCTestSetupStep.step(forStartFailure: "Developer Mode is disabled") == XCTestSetupStep.developerMode)
        #expect(XCTestSetupStep.step(forStartFailure: "the device is locked") == XCTestSetupStep.unlock)
        #expect(XCTestSetupStep.step(forStartFailure: "something else") == nil)
    }
}

@Suite struct XCTestRunnerBuildTests {
    @Test func aSessionCopyCarriesTheEnvironmentToEveryTestTarget() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("xctestrun-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appendingPathComponent("Runner.xctestrun")
        let plist: [String: Any] = [
            "__xctestrun_metadata__": ["FormatVersion": 2],
            "TestConfigurations": [["TestTargets": [["BlueprintName": "CmuxPhoneDriverRunner", "EnvironmentVariables": ["KEEP": "1"]]]]],
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: original)
        let session = try XCTestRunnerBuild(xctestrun: original).session(environment: ["CMUX_PHONE_DRIVER_TOKEN": "t"], name: "phone")
        #expect(session.deletingLastPathComponent() == original.deletingLastPathComponent())
        let read = try PropertyListSerialization.propertyList(from: Data(contentsOf: session), format: nil) as? [String: Any]
        let target = ((read?["TestConfigurations"] as? [[String: Any]])?.first?["TestTargets"] as? [[String: Any]])?.first
        #expect((target?["EnvironmentVariables"] as? [String: String]) == ["KEEP": "1", "CMUX_PHONE_DRIVER_TOKEN": "t"])
        #expect((target?["TestingEnvironmentVariables"] as? [String: String])?["CMUX_PHONE_DRIVER_TOKEN"] == "t")
        let mode = try FileManager.default.attributesOfItem(atPath: session.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }
}

@Suite struct XCTestIPhoneDriverTests {
    /// A runner that speaks PROTOCOL.md on a TCP port: the driver reaches it as it reaches a phone's tunnel address.
    @Test(.timeLimit(.minutes(1))) func theDriverTalksToARunnerThroughTheTunnelAddress() async throws {
        let runner = try FakeRunner(token: nil)
        defer { runner.stop() }
        let devicectl = FakePhoneRunner()
        devicectl.answer(["devicectl", "device", "info", "details"], PhoneCommandResult(status: 0, stdout: Data("""
        {"result": {"connectionProperties": {"pairingState": "paired", "tunnelState": "connected", "tunnelIPAddress": "127.0.0.1",
          "transportType": "wired"}, "deviceProperties": {"developerModeStatus": "enabled"}}}
        """.utf8)))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let xctestrun = folder.appendingPathComponent("R.xctestrun")
        try PropertyListSerialization.data(fromPropertyList: ["TestConfigurations": [["TestTargets": [[String: Any]()]]]], format: .xml, options: 0)
            .write(to: xctestrun)
        let driver = XCTestIPhoneDriver(runner: devicectl, usbmux: UsbmuxClient(socketPath: "/nonexistent/usbmuxd"),
                                        build: { XCTestRunnerBuild(xctestrun: xctestrun) }, port: runner.port)
        #expect(await driver.readiness("PHONE") == .ready)
        #expect(try await driver.screenPoints("PHONE") == PhonePoint(x: 402, y: 874))
        try await driver.send(.tap(PhonePoint(x: 10, y: 20)), to: "PHONE")
        let tree = try await driver.accessibilityTree("PHONE")
        #expect(tree.flattened.map(\.label) == ["Settings", "About"])
        await #expect(throws: PhoneError.self) { try await driver.send(.appearance(.dark), to: "PHONE") }
        await #expect(throws: PhoneDriverError.refused(code: "bad_request", message: "nope")) {
            try await driver.perform(["cmd": "refuse"], on: "PHONE")
        }
        // xcodebuild was started once, for this phone, with the runner's one test.
        let started = devicectl.started.map(\.arguments)
        #expect(started.count == 1)
        #expect(started.first?.contains("-only-testing:CmuxPhoneDriverRunner/DriverRunnerTests/testServe") == true)
        #expect(started.first?.contains("id=PHONE") == true)
        let taps = runner.requests.filter { $0["cmd"] as? String == "tap" }
        #expect(taps.count == 1 && taps.first?["x"] as? Double == 10)
    }

    /// A runner that takes a request and never answers (XCTest stuck on an event) fails the call in time with a
    /// short error, is ended, and the next call starts a fresh runner instead of waiting on the stuck one.
    @Test(.timeLimit(.minutes(1))) func aRunnerThatNeverAnswersTimesOutAndIsReplaced() async throws {
        let runner = try FakeRunner(token: nil)
        defer { runner.stop() }
        let devicectl = FakePhoneRunner()
        devicectl.answer(["devicectl", "device", "info", "details"], PhoneCommandResult(status: 0, stdout: Data("""
        {"result": {"connectionProperties": {"pairingState": "paired", "tunnelState": "connected", "tunnelIPAddress": "127.0.0.1",
          "transportType": "wired"}, "deviceProperties": {"developerModeStatus": "enabled"}}}
        """.utf8)))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let xctestrun = folder.appendingPathComponent("R.xctestrun")
        try PropertyListSerialization.data(fromPropertyList: ["TestConfigurations": [["TestTargets": [[String: Any]()]]]], format: .xml, options: 0)
            .write(to: xctestrun)
        let driver = XCTestIPhoneDriver(runner: devicectl, usbmux: UsbmuxClient(socketPath: "/nonexistent/usbmuxd"),
                                        build: { XCTestRunnerBuild(xctestrun: xctestrun) }, port: runner.port, replyTimeout: 0.5)
        _ = try await driver.screenPoints("PHONE")
        let clock = ContinuousClock()
        let began = clock.now
        await #expect(throws: PhoneError.timedOut(what: "button")) {
            try await driver.send(.button(.home), to: "PHONE")
        }
        #expect(clock.now - began < .seconds(5))
        #expect(devicectl.started.count == 1)
        // The stuck runner was ended; the next call starts another and is answered.
        #expect(try await driver.screenPoints("PHONE") == PhonePoint(x: 402, y: 874))
        #expect(devicectl.started.count == 2)
    }

    @Test func replyTimeoutsGrowWithTypingAndGestures() {
        #expect(PhoneDriverWire.timeout(for: ["cmd": "tap"]) == PhoneDriverWire.replyTimeout)
        #expect(PhoneDriverWire.timeout(for: ["cmd": "type", "text": String(repeating: "a", count: 300)], base: 15) == 45)
        #expect(PhoneDriverWire.timeout(for: PhoneDriverWire.drag(from: PhonePoint(x: 0, y: 0), to: PhonePoint(x: 1, y: 1),
                                                                  seconds: 2, hold: 1), base: 15) == 18)
        #expect(PhoneDriverWire.timeout(for: PhoneDriverWire.key("delete", repeat: 20), base: 15) == 17)
    }

    @Test func readinessNamesTheSetupStepBeforeAnythingStarts() async throws {
        let devicectl = FakePhoneRunner()
        devicectl.answer(["devicectl"], PhoneCommandResult(status: 0, stdout: Data("""
        {"result": {"connectionProperties": {"pairingState": "paired"}, "deviceProperties": {"developerModeStatus": "disabled"}}}
        """.utf8)))
        let driver = XCTestIPhoneDriver(runner: devicectl, build: { XCTestRunnerBuild(xctestrun: nil) })
        #expect(await driver.readiness("PHONE") == .needsSetup(XCTestSetupStep.developerMode))
        let offline = FakePhoneRunner()
        offline.answer(["devicectl"], PhoneCommandResult(status: 1, stderr: "not found"))
        #expect(await XCTestIPhoneDriver(runner: offline).readiness("PHONE") == .needsSetup(XCTestSetupStep.notConnected))
        let noBuild = FakePhoneRunner()
        noBuild.answer(["devicectl"], PhoneCommandResult(status: 0, stdout: Data("""
        {"result": {"connectionProperties": {"pairingState": "paired"}, "deviceProperties": {"developerModeStatus": "enabled"}}}
        """.utf8)))
        #expect(await XCTestIPhoneDriver(runner: noBuild, build: { XCTestRunnerBuild(xctestrun: nil) }).readiness("PHONE")
            == .needsSetup(XCTestSetupStep.installDriver))
        #expect(devicectl.started.isEmpty)
    }
}

// MARK: fakes

/// A Unix-socket server that hands each connection to `handler` on its own thread.
final class FakeUnixServer: @unchecked Sendable {
    let fd: Int32
    let path: String

    init(path: String) throws {
        self.path = path
        unlink(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            let bytes = Array(path.utf8)
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 4) == 0 else { throw POSIXError(.EADDRINUSE) }
    }

    func serve(_ handler: @escaping @Sendable (Int32) -> Void) {
        Thread.detachNewThread { [fd] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { return }
                Thread.detachNewThread { handler(client); close(client) }
            }
        }
    }

    func stop() {
        close(fd)
        unlink(path)
    }

    static func readExactly(_ fd: Int32, _ count: Int) -> Data? {
        var data = Data(count: count)
        var got = 0
        while got < count {
            let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
            if n <= 0 { return nil }
            got += n
        }
        return data
    }

    static func readPacket(_ fd: Int32) -> [String: Any]? {
        guard let header = readExactly(fd, 16), let length = UsbmuxPacket.length(ofHeader: header),
              let body = readExactly(fd, length - 16) else { return nil }
        return try? UsbmuxPacket.decodeBody(body)
    }

    static func writePacket(_ fd: Int32, _ message: [String: Any]) {
        guard let data = try? UsbmuxPacket.encode(message, tag: 1) else { return }
        data.withUnsafeBytes { _ = write(fd, $0.baseAddress!, $0.count) }
    }
}

/// A TCP server on 127.0.0.1 that answers PROTOCOL.md like the phone's runner.
final class FakeRunner: @unchecked Sendable {
    let fd: Int32
    let port: UInt16
    private let lock = NSLock()
    private var seen: [[String: Any]] = []

    var requests: [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return seen
    }

    init(token: String?) throws {
        // A local until `port` is set: a closure reading `self.fd` before then captures a half-built self.
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        fd = sock
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(sock, 4) == 0 else { throw POSIXError(.EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(sock, $0, &length) }
        }
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { return }
                Thread.detachNewThread { [self] in serve(client); close(client) }
            }
        }
    }

    func stop() { close(fd) }

    private func serve(_ client: Int32) {
        while let header = FakeUnixServer.readExactly(client, 4) {
            let length = header.reduce(0) { $0 << 8 | Int($1) }
            guard let body = FakeUnixServer.readExactly(client, length),
                  let request = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return }
            lock.lock(); seen.append(request); lock.unlock()
            // A stuck runner: holds the request and answers nothing until the Mac hangs up.
            if request["cmd"] as? String == "button", request["button"] as? String == "home" {
                _ = FakeUnixServer.readExactly(client, 1)
                return
            }
            let reply: [String: Any] = switch request["cmd"] as? String {
            case "hello": ["ok": request["token"] is String]
            case "size": ["ok": true, "width": 402, "height": 874]
            case "tap": ["ok": true]
            case "tree": ["ok": true, "root": ["type": "Application", "label": "Settings", "frame": [0, 0, 402, 874],
                                                "children": [["type": "Button", "label": "About", "frame": [0, 100, 402, 52]]]]]
            default: ["ok": false, "code": "bad_request", "error": "nope"]
            }
            let json = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data()
            var frame = Data()
            withUnsafeBytes(of: UInt32(json.count).bigEndian) { frame.append(contentsOf: $0) }
            frame.append(json)
            frame.append(contentsOf: [0, 0, 0, 0])
            frame.withUnsafeBytes { _ = write(client, $0.baseAddress!, $0.count) }
        }
    }
}
