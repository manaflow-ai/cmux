import CmuxNextCompat
public import Foundation

/// A wired iPhone's live screen, as QuickTime's New Movie Recording captures it, through the Computer Use helper,
/// which holds the Camera grant: the person allows it once, with Allow Camera in Settings › iPhone Use
/// (``requestCamera()``; capturing never asks). The helper runs one capture session per phone,
/// started on demand and stopped once nothing uses it (the worker's `iphone_capture`). Only the cable is needed, so
/// it serves the Cable driver's screenshots and the phone pane's video whichever connection drives input.
///
/// The phone is named by its UDID and its lockdown `DeviceName`, which is the capture device's name; the worker also
/// checks the frame's shape against the phone's screen in points, and refuses a name two capture devices share. Any
/// refusal (`capture_no_device`, `capture_ambiguous`, `capture_mismatch`, `capture_no_frame`, `permission`, an older
/// helper's `bad_request` or `helper_outdated`) means no live frames: callers take stills as before.
public final class IPhoneLiveCapture: Sendable {
    /// The newest frame's size in pixels, as a still was written from it.
    public struct Still: Sendable, Equatable {
        public var width: Int
        public var height: Int
    }

    /// Where the phone's frames stream (127.0.0.1), and the secret the connection opens with.
    public struct Watch: Sendable, Equatable {
        public var port: UInt16
        public var secret: String
    }

    /// How long a still waits for the session's first frame (the device shows 0.4 to 0.9 s after it is allowed, its
    /// first frame 0.9 to 2 s after the session starts; 2026-12-19, iPhone 16 Plus on iOS 27.2). A cold first still
    /// through the real worker once took over 2.5 s, so 5 s (the worker allows 8, the daemon a call 20).
    public static let firstFrameWait: Duration = .seconds(5)

    private let host: any BluetoothHosting
    private let readName: @Sendable (String) async -> String?
    /// Lockdown names per phone: read once (a few hundred ms over lockdown), dropped when the helper finds no device
    /// of that name (the phone was renamed or unplugged).
    private let names = Mutex([String: String]())
    /// The helper's process id, from its last Camera answer (`pid`), so the app can hand it the front for macOS's
    /// Camera dialog (``requestCamera()``).
    private let helperPID = Mutex<Int32?>(nil)
    private let frontForDialog: @MainActor @Sendable (Int32) -> Int32?

    /// `host`: the Computer Use helper (``BluetoothHostCall``). `deviceName`: a wired phone's lockdown name (tests).
    public convenience init(host: any BluetoothHosting) {
        self.init(host: host, deviceName: { udid in
            await Task.detached(priority: .userInitiated) { LockdownValues.read(udid: udid)?.deviceName }.value
        }, frontForDialog: IPhoneLiveCapture.yieldFront(toHelper:))
    }

    /// `frontForDialog`: hands the app's activation to the helper's pid for the Camera dialog and returns the app's
    /// own pid to give it back to, or nil when the app is not active (tests fake it).
    init(host: any BluetoothHosting, deviceName: @escaping @Sendable (String) async -> String?,
         frontForDialog: @escaping @MainActor @Sendable (Int32) -> Int32? = { _ in nil }) {
        self.host = host
        readName = deviceName
        self.frontForDialog = frontForDialog
    }

    /// Writes a PNG of the phone's newest frame to `file`, starting its session if none runs and waiting up to `wait`
    /// for a first frame. Throws the helper's refusal (``BluetoothHostError``) or ``PhoneError``.
    public func still(_ udid: String, points: PhonePoint?, to file: URL, wait: Duration = firstFrameWait) async throws -> Still {
        var request = try await request("capture", udid, points: points)
        request["path"] = file.path
        request["wait_ms"] = Int(wait.components.seconds * 1000 + wait.components.attoseconds / 1_000_000_000_000_000)
        let answer = try await call(request, udid)
        guard let width = answer["width"] as? Int, let height = answer["height"] as? Int, width > 0, height > 0 else {
            throw PhoneError.unreadable(what: "the iPhone capture's answer")
        }
        return Still(width: width, height: height)
    }

    /// Starts the phone's session (if none runs) and returns where its frames stream; the session runs while a
    /// connection to it stays open.
    public func watch(_ udid: String, points: PhonePoint?) async throws -> Watch {
        let answer = try await call(try await request("capture_watch", udid, points: points), udid)
        guard let port = (answer["port"] as? Int).flatMap(UInt16.init(exactly:)), port > 0,
              let secret = answer["secret"] as? String, !secret.isEmpty else {
            throw PhoneError.unreadable(what: "the iPhone capture's answer")
        }
        return Watch(port: port, secret: secret)
    }

    /// The helper's Camera grant, read without asking (`camera_status`). Nil when no helper answers or an older one
    /// has no such op: the setup then shows no Camera row.
    public func camera() async -> IPhoneCameraAccess? {
        await cameraCall("camera_status").access
    }

    /// The person pressed Allow Camera: the helper asks macOS once while the grant was never decided (its dialog) and
    /// answers the person's choice, or `answered: false` while the dialog is still open (`camera_request`).
    ///
    /// macOS shows the helper's dialog only while the helper is the active app; asked from the background it waits
    /// unseen (2026-12-22: tccd "Delaying prompt", and the live screen never started). So while cmux is active it
    /// hands the helper the front for the dialog, and the helper gives it back once the person answered
    /// (`return_pid`). With cmux in the background the dialog waits until the person comes back.
    public func requestCamera() async -> (access: IPhoneCameraAccess?, answered: Bool) {
        var fields: [String: Any] = ["op": "camera_request"]
        if let helper = helperPID.withLock({ $0 }), let back = await frontForDialog(helper) {
            fields["return_pid"] = Int(back)
        }
        return await cameraCall(fields)
    }

    private func cameraCall(_ op: String) async -> (access: IPhoneCameraAccess?, answered: Bool) {
        await cameraCall(["op": op])
    }

    private func cameraCall(_ fields: [String: Any]) async -> (access: IPhoneCameraAccess?, answered: Bool) {
        var access: IPhoneCameraAccess?
        var answered = true
        do {
            let reply = try await host.call(try JSONSerialization.data(withJSONObject: fields))
            let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any]
            if let pid = (object?["pid"] as? Int).flatMap(Int32.init(exactly:)), pid > 0 { helperPID.withLock { $0 = pid } }
            access = (object?["camera"] as? String).flatMap(IPhoneCameraAccess.init(rawValue:))
            answered = object?["answered"] as? Bool ?? true
        } catch let error as BluetoothHostError where error.code == "capture_unavailable" {
            access = .unavailable
        } catch {
            access = nil
        }
        return (access, answered)
    }

    private func request(_ op: String, _ udid: String, points: PhonePoint?) async throws -> [String: Any] {
        guard let name = await deviceName(udid) else {
            throw BluetoothHostError(code: "capture_no_device", message: "the iPhone is not wired and trusted")
        }
        var request: [String: Any] = ["op": op, "udid": udid, "device_name": name]
        if let points { request["points"] = [points.x, points.y] }
        return request
    }

    private func deviceName(_ udid: String) async -> String? {
        if let known = names.withLock({ $0[udid] }) { return known }
        guard let name = await readName(udid), !name.isEmpty else { return nil }
        names.withLock { $0[udid] = name }
        return name
    }

    private func call(_ request: [String: Any], _ udid: String) async throws -> [String: Any] {
        let reply: Data
        do {
            reply = try await host.call(try JSONSerialization.data(withJSONObject: request))
        } catch let error as BluetoothHostError {
            if error.code == "capture_no_device" { _ = names.withLock { $0.removeValue(forKey: udid) } }
            throw error
        }
        guard let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            throw PhoneError.unreadable(what: "the iPhone capture's answer")
        }
        return object
    }
}
