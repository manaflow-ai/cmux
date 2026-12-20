import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextPhone

/// The Computer Use helper's capture side: answers each request with `answer` and records it.
final class FakeCaptureHost: BluetoothHosting, Sendable {
    private let state = Mutex<[Data]>([])
    private let answer: @Sendable ([String: Any]) throws -> [String: Any]

    init(_ answer: @escaping @Sendable ([String: Any]) throws -> [String: Any]) {
        self.answer = answer
    }

    var requests: [[String: Any]] {
        state.withLock { $0 }.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func call(_ request: Data) async throws -> Data {
        state.withLock { $0.append(request) }
        let fields = try JSONSerialization.jsonObject(with: request) as? [String: Any] ?? [:]
        return try JSONSerialization.data(withJSONObject: try answer(fields))
    }
}

/// The Cable driver's live screen (CableLiveScreen.swift): the newest frame of the phone's capture is each screenshot,
/// and every way the capture can fail takes the still from the session screen, then devicectl's, as before.
@Suite struct CableLiveScreenTests {
    static let udid = "00008140-001E3C840E8B001C"
    static let name = "iPhone (2)"

    static func screen(_ host: FakeCaptureHost, helper: FakeCableHelper = FakeCableHelper(failure: .missing),
                       devicectl: FixedCableScreen = FixedCableScreen(), name: String? = CableLiveScreenTests.name) -> CableLiveScreen {
        let capture = IPhoneLiveCapture(host: host, deviceName: { _ in name })
        return CableLiveScreen(capture: capture, fallback: CableSessionScreen(helper: helper, fallback: devicectl))
    }

    static func file() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("cable-live-\(UUID().uuidString).png")
    }

    /// The capture wrote the still: neither the session nor devicectl takes one, and the request names the phone by
    /// its UDID and lockdown name, with its screen in points for the helper's check.
    @Test func aLiveFrameIsTheScreenshot() async throws {
        let host = FakeCaptureHost { fields in ["path": fields["path"] ?? "", "width": 1290, "height": 2796, "age_ms": 12] }
        let helper = FakeCableHelper(["screenshot": ["ok": true]])
        let devicectl = FixedCableScreen()
        let file = Self.file()
        try await Self.screen(host, helper: helper, devicectl: devicectl).screenshot(Self.udid, to: file)
        let request = try #require(host.requests.first)
        #expect(request["op"] as? String == "capture")
        #expect(request["udid"] as? String == Self.udid)
        #expect(request["device_name"] as? String == Self.name)
        #expect(request["path"] as? String == file.path)
        #expect(request["points"] as? [Double] == [430, 932])
        #expect(request["wait_ms"] as? Int == 2500)
        #expect(!helper.ops.contains("screenshot"), "the session takes no still")
        #expect(devicectl.stills == 0)
    }

    /// No frame in time, no capture device, an older helper, a refusal that is not the helper's, or no lockdown name:
    /// the session's still, and devicectl's when the session can't.
    @Test func anyCaptureFailureFallsBackToTheSessionThenDevicectl() async throws {
        let refusals: [any Error] = [BluetoothHostError(code: "capture_no_frame", message: "no frame"),
                                     BluetoothHostError(code: "capture_no_device", message: "no device"),
                                     BluetoothHostError(code: "bad_request", message: "unknown iphone-bluetooth op capture_watch"),
                                     CocoaError(.fileWriteUnknown)]
        for refusal in refusals {
            let host = FakeCaptureHost { _ in throw refusal }
            // The session wrote the still (its file exists): devicectl takes none.
            let file = Self.file()
            FileManager.default.createFile(atPath: file.path, contents: Data("png".utf8))
            defer { try? FileManager.default.removeItem(at: file) }
            let session = FakeCableHelper(["screenshot": ["ok": true]])
            let devicectl = FixedCableScreen()
            try await Self.screen(host, helper: session, devicectl: devicectl).screenshot(Self.udid, to: file)
            #expect(session.ops == ["screenshot"], "\(refusal)")
            #expect(devicectl.stills == 0)
            // The session can't either: devicectl's.
            let dead = FixedCableScreen()
            try await Self.screen(host, devicectl: dead).screenshot(Self.udid, to: Self.file())
            #expect(dead.stills == 1, "\(refusal)")
        }
        let unnamed = FakeCaptureHost { _ in [:] }
        let devicectl = FixedCableScreen()
        try await Self.screen(unnamed, devicectl: devicectl, name: nil).screenshot(Self.udid, to: Self.file())
        #expect(unnamed.requests.isEmpty, "a phone with no lockdown name (not wired) is not asked for")
        #expect(devicectl.stills == 1)
        // An answer with no frame size is no still either.
        let unsized = FakeCaptureHost { _ in ["path": "/tmp/x.png"] }
        let fallback = FixedCableScreen()
        try await Self.screen(unsized, devicectl: fallback).screenshot(Self.udid, to: Self.file())
        #expect(fallback.stills == 1)
    }

    /// The points are the newest frame over the learned scale (3x here), so a rotation shows with no devicectl read;
    /// before a frame, and after a still that fell back, they are the fallback's.
    @Test func pointsFollowTheFrame() async throws {
        let phone = FakeCapturedPhone()
        let host = FakeCaptureHost { _ in try phone.answer() }
        let screen = Self.screen(host)
        #expect(try await screen.screenPoints(Self.udid) == PhonePoint(x: 430, y: 932))
        try await screen.screenshot(Self.udid, to: Self.file())
        #expect(try await screen.screenPoints(Self.udid) == PhonePoint(x: 430, y: 932))
        phone.set(width: 2796, height: 1290)
        try await screen.screenshot(Self.udid, to: Self.file())
        #expect(try await screen.screenPoints(Self.udid) == PhonePoint(x: 932, y: 430), "turned: the frame's, not devicectl's")
        phone.fail()
        try await screen.screenshot(Self.udid, to: Self.file())
        #expect(try await screen.screenPoints(Self.udid) == PhonePoint(x: 430, y: 932), "no frame: the fallback's")
    }

    @Test func theScaleIsWhole() {
        #expect(CableLiveScreen.scale(.init(width: 1290, height: 2796), points: PhonePoint(x: 430, y: 932)) == 3)
        #expect(CableLiveScreen.scale(.init(width: 828, height: 1792), points: PhonePoint(x: 414, y: 896)) == 2)
        #expect(CableLiveScreen.scale(.init(width: 1000, height: 2796), points: PhonePoint(x: 430, y: 800)) == nil, "3.5x")
        #expect(CableLiveScreen.scale(.init(width: 1290, height: 2796), points: PhonePoint(x: 0, y: 0)) == nil)
    }

    /// The helper's capture refusals read as their own codes (any of them means stills).
    @Test func captureRefusalsKeepTheirCodes() {
        for code in ["capture_no_frame", "capture_no_device", "capture_ambiguous", "capture_mismatch", "capture_unavailable"] {
            #expect(BluetoothHostError.parse("remote host refused: \(code): why").code == code)
        }
    }

    /// The pane's watch names the phone the same way and reads the port and secret.
    @Test func aWatchReadsThePortAndSecret() async throws {
        let host = FakeCaptureHost { _ in ["port": 50_123, "secret": "ab12"] }
        let capture = IPhoneLiveCapture(host: host, deviceName: { _ in Self.name })
        let watch = try await capture.watch(Self.udid, points: PhonePoint(x: 430, y: 932))
        #expect(watch == IPhoneLiveCapture.Watch(port: 50_123, secret: "ab12"))
        let request = try #require(host.requests.first)
        #expect(request["op"] as? String == "capture_watch")
        #expect(request["device_name"] as? String == Self.name)
        let broken = IPhoneLiveCapture(host: FakeCaptureHost { _ in ["port": 0] }, deviceName: { _ in Self.name })
        await #expect(throws: PhoneError.self) { try await broken.watch(Self.udid, points: nil) }
    }
}

/// A phone whose capture answers its current frame size, until it fails.
final class FakeCapturedPhone: Sendable {
    private let state = Mutex((width: 1290, height: 2796, failing: false))

    func set(width: Int, height: Int) {
        state.withLock { $0.width = width; $0.height = height }
    }

    func fail() {
        state.withLock { $0.failing = true }
    }

    func answer() throws -> [String: Any] {
        let now = state.withLock { $0 }
        if now.failing { throw BluetoothHostError(code: "capture_no_frame", message: "no frame") }
        return ["width": now.width, "height": now.height]
    }
}
