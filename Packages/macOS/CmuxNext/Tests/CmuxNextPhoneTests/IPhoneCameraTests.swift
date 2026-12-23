import CmuxNextActions
import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextPhone
@testable import CmuxNextPhoneActions

/// The live screen's Camera grant (the Computer Use helper's): Settings › iPhone Use reads it without asking; the
/// person's own press of Allow Camera and an agent's first iPhone Use action ask macOS (`camera_request`); once Camera was turned off the press opens
/// Privacy & Security › Camera instead. Before this, nothing ever asked, the helper had no Camera usage string, and a
/// fresh Mac's pane fell back to stills with no way to turn the live screen on.
@MainActor
@Suite struct IPhoneCameraTests {
    /// The fake helper's grant, changed by its dialog's answer.
    final class Grant: Sendable {
        private let state: Mutex<String>
        init(_ state: String) { self.state = Mutex(state) }
        var value: String { state.withLock { $0 } }
        func set(_ value: String) { state.withLock { $0 = value } }
    }

    /// A helper whose grant is `state`, answering the dialog with `answer` (nil: still open).
    static func host(_ state: String, answer: String? = "granted", refusal: BluetoothHostError? = nil) -> FakeCaptureHost {
        let grant = Grant(state)
        return FakeCaptureHost { fields in
            if let refusal { throw refusal }
            switch fields["op"] as? String {
            case "camera_status":
                return ["camera": grant.value]
            case "camera_request":
                guard grant.value == "not_determined" else {
                    return ["camera": grant.value, "asked": false, "answered": true]
                }
                guard let answer else { return ["camera": "not_determined", "asked": true, "answered": false] }
                grant.set(answer)
                return ["camera": answer, "asked": true, "answered": true]
            default:
                return [:]
            }
        }
    }

    static func service(_ host: FakeCaptureHost?) -> PhoneService {
        let folder = FileManager.default.temporaryDirectory.appending(path: "iphone-camera-\(UUID().uuidString)")
        let service = PhoneService(backend: XcodePhoneBackend(runner: FakePhoneRunner()), recordings: folder.appending(path: "recordings"),
                                   scratch: folder.appending(path: "scratch"))
        service.liveCapture = host.map { IPhoneLiveCapture(host: $0, deviceName: { _ in "iPhone" }) }
        return service
    }

    static func ops(_ host: FakeCaptureHost) -> [String] { host.requests.compactMap { $0["op"] as? String } }

    nonisolated static let buttons: [(IPhoneCameraAccess, Bool, IPhoneCameraStatus.Button?)] = [
        (.notDetermined, false, .allow),
        (.denied, false, .openSettings),
        (.granted, false, nil),
        (.restricted, false, nil),
        (.unavailable, false, nil),
        (.notDetermined, true, nil),
    ]

    @Test(arguments: IPhoneCameraTests.buttons)
    func eachStateOffersItsOneButton(access: IPhoneCameraAccess, asking: Bool, button: IPhoneCameraStatus.Button?) {
        let status = IPhoneCameraStatus(access: access, asking: asking)
        #expect(status.button == button)
        #expect((status.buttonTitle != nil) == (button != nil))
        #expect(!status.line.isEmpty)
        #expect(status.isReady == (access == .granted))
    }

    @Test func readingTheGrantNeverAsks() async {
        let host = Self.host("not_determined")
        let service = Self.service(host)
        await service.readCamera()
        #expect(service.camera == IPhoneCameraStatus(access: .notDetermined))
        #expect(Self.ops(host) == ["camera_status"])
    }

    @Test func allowCameraAsksOnceAndShowsTheAnswer() async {
        let host = Self.host("not_determined", answer: "granted")
        let service = Self.service(host)
        await service.readCamera()
        var opened: [URL] = []
        let ask = service.allowCamera(open: { opened.append($0) })
        #expect(service.camera?.asking == true, "the row waits on the dialog at once, with no button")
        #expect(service.camera?.button == nil)
        await ask?.value
        #expect(service.camera == IPhoneCameraStatus(access: .granted))
        #expect(Self.ops(host) == ["camera_status", "camera_request"])
        #expect(opened.isEmpty)
    }

    @Test func aDialogStillOpenKeepsTheRowWaitingThroughReads() async {
        let host = Self.host("not_determined", answer: nil)
        let service = Self.service(host)
        await service.readCamera()
        await service.allowCamera(open: { _ in })?.value
        #expect(service.camera == IPhoneCameraStatus(access: .notDetermined, asking: true))
        await service.readCamera()
        #expect(service.camera?.asking == true, "a read while the dialog is open never offers Allow Camera again")
    }

    /// 2026-12-21: an agent drove a plugged-in iPhone and the pane showed only stills, because nothing had asked for
    /// Camera. An agent's first iPhone Use action now has macOS ask, and waits for the answer.
    @Test func anAgentsFirstUseAsksForCameraAndWaitsForTheAnswer() async {
        let host = Self.host("not_determined", answer: "granted")
        let service = Self.service(host)
        await service.askCameraForAgent()
        #expect(service.camera == IPhoneCameraStatus(access: .granted))
        #expect(Self.ops(host) == ["camera_status", "camera_request"])
        await service.askCameraForAgent()
        #expect(Self.ops(host) == ["camera_status", "camera_request"], "an answered grant is never asked or read again")
    }

    @Test func actionsDuringOneAskShareIt() async {
        let host = Self.host("not_determined", answer: "granted")
        let service = Self.service(host)
        async let first: Void = service.askCameraForAgent()
        async let second: Void = service.askCameraForAgent()
        _ = await (first, second)
        #expect(Self.ops(host).filter { $0 == "camera_request" }.count == 1)
        #expect(service.camera == IPhoneCameraStatus(access: .granted))
    }

    @Test func anAgentNeverAsksAgainOnceAnsweredOrWhileTheDialogIsOpen() async {
        for state in ["denied", "granted", "restricted"] {
            let host = Self.host(state)
            let service = Self.service(host)
            await service.askCameraForAgent()
            await service.askCameraForAgent()
            #expect(Self.ops(host) == ["camera_status"], "\(state)")
        }
        let open = Self.host("not_determined", answer: nil)
        let waiting = Self.service(open)
        await waiting.askCameraForAgent()
        #expect(waiting.camera == IPhoneCameraStatus(access: .notDetermined, asking: true))
        await waiting.askCameraForAgent()
        #expect(Self.ops(open).filter { $0 == "camera_request" }.count == 1, "an open dialog is not asked for twice")
        let none = Self.service(nil)
        await none.askCameraForAgent()
        #expect(none.camera == nil)
    }

    @Test func cameraTurnedOffOpensItsSettingsAndNeverAsks() async {
        let host = Self.host("denied")
        let service = Self.service(host)
        await service.readCamera()
        var opened: [URL] = []
        #expect(service.allowCamera(open: { opened.append($0) }) == nil)
        #expect(opened == [IPhoneCameraStatus.settingsURL].compactMap { $0 })
        #expect(opened.count == 1)
        #expect(opened.first?.absoluteString.hasSuffix("Privacy_Camera") == true)
        #expect(!Self.ops(host).contains("camera_request"))
    }

    @Test func aGrantedOrBlockedCameraIsOnlyReadAgain() async {
        for state in ["granted", "restricted"] {
            let host = Self.host(state)
            let service = Self.service(host)
            await service.readCamera()
            var opened: [URL] = []
            await service.allowCamera(open: { opened.append($0) })?.value
            #expect(!Self.ops(host).contains("camera_request"), "\(state)")
            #expect(opened.isEmpty)
        }
    }

    @Test func noHelperOrAnOlderOneShowsNoRow() async {
        let none = Self.service(nil)
        await none.readCamera()
        #expect(none.camera == nil)
        #expect(none.allowCamera(open: { _ in }) == nil)
        let older = Self.service(Self.host("granted", refusal: BluetoothHostError(code: "bad_request", message: "unknown iphone-bluetooth op camera_status")))
        await older.readCamera()
        #expect(older.camera == nil)
        let noCapture = Self.service(Self.host("granted", refusal: BluetoothHostError(code: "capture_unavailable", message: "no capture")))
        await noCapture.readCamera()
        #expect(noCapture.camera == IPhoneCameraStatus(access: .unavailable))
    }

    @Test func settingsCarriesTheRow() {
        guard case .object(let row) = IPhoneUsePage.cameraJSON(IPhoneCameraStatus(access: .denied)) else {
            Issue.record("the camera row is not an object")
            return
        }
        #expect(row["state"] == .string("denied"))
        #expect(row["button"] == .string("open_settings"))
        #expect(row["busy"] == .bool(false))
        #expect(row["ready"] == .bool(false))
        guard case .object(let status) = IPhoneUsePage.statusJSON(
            IPhoneBluetoothStatus(phone: nil, phoneName: "iPhone", next: nil, macName: "Mac"),
            camera: IPhoneCameraStatus(access: .notDetermined, asking: true)),
            case .object(let asking)? = status["camera"] else {
            Issue.record("the status carries no camera row")
            return
        }
        #expect(asking["busy"] == .bool(true))
        #expect(asking["button"] == .null)
    }

    /// Only the person's own press asks: the palette or the settings page's HID-backed click (both `user`), never the
    /// CLI, MCP, a script, another device, a page run with no click, or the control socket claiming `user`.
    @Test func onlyThePersonsPressAsks() {
        #expect(IPhoneCameraActions.isPersonsPress(ActionInvocation(origin: .user)))
        for origin in ActionOrigin.allCases where origin != .user {
            #expect(!IPhoneCameraActions.isPersonsPress(ActionInvocation(origin: origin)), "\(origin)")
        }
        var socket = ActionInvocation(origin: .user)
        socket.viaControlSocket = true
        #expect(!IPhoneCameraActions.isPersonsPress(socket))
    }

    /// A pane opened before Camera was allowed had its live screen refused and kept stills until it was reopened
    /// (2026-12-22, iPhone 16 Plus): the tab asks the helper again once the grant changed, never under the same one.
    @Test func aRefusedLiveScreenIsAskedAgainOnceCameraChanges() {
        let unasked = IPhoneCameraStatus(access: .notDetermined, asking: false)
        let allowed = IPhoneCameraStatus(access: .granted, asking: false)
        let slot = IPhoneStreamSlot(id: PhoneDeviceID(mode: .device, raw: "u"), camera: unasked)
        #expect(!slot.mayRetry(camera: unasked))
        #expect(!slot.mayRetry(camera: allowed))
        slot.refused = true
        #expect(!slot.mayRetry(camera: unasked))
        #expect(slot.mayRetry(camera: allowed))
        // Asked before the grant was read at all: the first read is a change.
        let early = IPhoneStreamSlot(id: PhoneDeviceID(mode: .device, raw: "u"), camera: nil)
        early.refused = true
        #expect(early.mayRetry(camera: unasked))
    }

    /// macOS showed no Camera dialog for the helper asked from the background (2026-12-22, iPhone 16 Plus: tccd
    /// "Delaying prompt", the pane stayed on stills): the ask hands the helper the front, by the pid its status
    /// named, and passes cmux's pid back; with cmux not active nothing is handed and the ask goes as before.
    @Test func theCameraAskHandsTheHelperTheFrontWhileCmuxIsActive() async {
        let pids = Mutex<[Int32]>([])
        for active in [true, false] {
            let host = FakeCaptureHost { fields in
                fields["op"] as? String == "camera_status" ? ["camera": "not_determined", "pid": 4242]
                    : ["camera": "granted", "asked": true, "answered": true]
            }
            let capture = IPhoneLiveCapture(host: host, deviceName: { _ in "iPhone" }, frontForDialog: { pid in
                pids.withLock { $0.append(pid) }
                return active ? 77 : nil
            })
            #expect(await capture.camera() == .notDetermined)
            #expect(await capture.requestCamera().access == .granted)
            let ask = host.requests.last
            #expect(ask?["op"] as? String == "camera_request")
            #expect(ask?["return_pid"] as? Int == (active ? 77 : nil))
        }
        #expect(pids.withLock { $0 } == [4242, 4242])
    }
}
