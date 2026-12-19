// The iPhone cable shim: the only code that calls Xcode's private CoreDevice frameworks. It is built against the
// hand-written interfaces in ../Stubs with `-undefined dynamic_lookup`, so it binds to whatever CoreDevice is
// installed when a host dlopens it. The host loads CoreDevice first (RTLD_GLOBAL), then this dylib: a missing or
// renamed symbol makes that dlopen fail with the symbol's name, which the host reports as "this Xcode's CoreDevice is
// not one the cable driver knows" and falls back to Bluetooth. Nothing here is exported but the C functions below;
// every one takes and returns plain C values or JSON (UTF-8, malloc'd, freed with iu_cd_free).

import CoreDevice
import CoreDeviceMediaStreamSupport
import CoreDeviceProtocols
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore

/// Bumped when a C signature or a JSON shape changes; the host refuses a shim whose version it does not know.
private let shimABIVersion: Int32 = 1

// MARK: - Plumbing

private let startNanos = DispatchTime.now().uptimeNanoseconds

private func nowMs() -> Double {
    // Read the lazily set start first: reading the clock first made the very first call negative (a trap).
    let start = startNanos
    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
}

private func json(_ object: [String: Any]) -> UnsafeMutablePointer<CChar> {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    return strdup(String(decoding: data, as: UTF8.self))!
}

private func failure(_ error: Error, _ extra: [String: Any] = [:]) -> UnsafeMutablePointer<CChar> {
    var object = extra
    object["ok"] = false
    object["error"] = String(describing: error)
    return json(object)
}

private struct ShimError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Runs async work to completion from a C caller's thread. The caller must not be the main thread while the main
/// run loop is needed (the probe runs commands on a worker thread and keeps the main run loop turning).
private func blocking<T>(_ operation: @escaping () async throws -> T) -> Result<T, Error> {
    let semaphore = DispatchSemaphore(value: 0)
    var result: Result<T, Error>?
    Task.detached {
        do { result = .success(try await operation()) } catch { result = .failure(error) }
        semaphore.signal()
    }
    semaphore.wait()
    return result!
}

private func device(udid: String) async throws -> RemoteDevice {
    let manager = DeviceManager.shared
    await manager.awaitFullInitialization()
    for (_, device) in manager.devices where device.deviceInfo.udid == udid {
        return device
    }
    throw ShimError("no CoreDevice device with udid \(udid)")
}

// MARK: - Session

/// One phone: its CoreDevice handle, the HID implementations once fetched, and the video stream once started.
private final class Session: @unchecked Sendable {
    let udid: String
    let device: RemoteDevice
    let lock = NSLock()
    var digitizer: (any HIDDigitizer)?
    var button: (any HIDButton)?
    var keyboard: (any HIDKeyboard)?
    var mediaSession: MediaStreamSession?
    var stream: (any VideoStream)?
    let layer = CALayer()
    var events: [[String: Any]] = []
    var firstFrameMs: Double?
    var pendingFrame: CheckedContinuation<Data, Error>?
    var attributes: [String: Any]?

    init(udid: String, device: RemoteDevice) {
        self.udid = udid
        self.device = device
    }

    func record(_ event: [String: Any]) {
        lock.lock(); events.append(event); lock.unlock()
    }

    func deliver(frame data: Data) {
        lock.lock()
        let continuation = pendingFrame
        pendingFrame = nil
        lock.unlock()
        continuation?.resume(returning: data)
    }
}

private var sessions: [Int: Session] = [:]
private var nextSessionID = 1
private let sessionsLock = NSLock()

private func session(_ handle: Int32) throws -> Session {
    sessionsLock.lock(); defer { sessionsLock.unlock() }
    guard let session = sessions[Int(handle)] else { throw ShimError("no session \(handle)") }
    return session
}

// MARK: - C ABI

@_cdecl("iu_cd_abi_version")
public func iu_cd_abi_version() -> Int32 { shimABIVersion }

@_cdecl("iu_cd_free")
public func iu_cd_free(_ pointer: UnsafeMutablePointer<CChar>?) { free(pointer) }

/// `{"ok":true,"devices":[{"udid":..,"name":..,"identifier":..}],"ms":..}`
@_cdecl("iu_cd_list")
public func iu_cd_list() -> UnsafeMutablePointer<CChar> {
    let start = nowMs()
    let result = blocking { () -> [[String: Any]] in
        let manager = DeviceManager.shared
        await manager.awaitFullInitialization()
        return manager.devices.values.map { device in
            let info = device.deviceInfo
            return ["udid": info.udid ?? "", "name": info.name ?? "", "identifier": info.identifier.uuidString]
        }
    }
    switch result {
    case .success(let devices): return json(["ok": true, "devices": devices, "ms": nowMs() - start])
    case .failure(let error): return failure(error)
    }
}

/// Opens a phone: finds it and connects (CoreDevice brings up its tunnel). `{"ok":true,"session":N,"ms":..}`
@_cdecl("iu_cd_open")
public func iu_cd_open(_ udidC: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar> {
    let udid = String(cString: udidC)
    let start = nowMs()
    let result = blocking { () -> RemoteDevice in
        let device = try await device(udid: udid)
        try await device.connect()
        return device
    }
    switch result {
    case .success(let device):
        sessionsLock.lock()
        let id = nextSessionID
        nextSessionID += 1
        sessions[id] = Session(udid: udid, device: device)
        sessionsLock.unlock()
        return json(["ok": true, "session": id, "ms": nowMs() - start])
    case .failure(let error):
        return failure(error, ["ms": nowMs() - start])
    }
}

/// Starts the mirrored primary display stream. Returns once the first frame has decoded (or `timeoutMs` passed):
/// `{"ok":true,"makeMs":..,"activateMs":..,"firstFrameMs":..}` (each from this call's start).
@_cdecl("iu_cd_stream_start")
public func iu_cd_stream_start(_ handle: Int32, _ timeoutMs: Int32) -> UnsafeMutablePointer<CChar> {
    let start = nowMs()
    do {
        let session = try session(handle)
        var timings: [String: Any] = [:]
        let result = blocking { () -> Void in
            let media = MediaStreamSession(clientSessionID: UUID())
            session.layer.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
            let stream = try await media.makeVideoStream(
                withConfiguration: .receiveMirroredPrimary(layer: session.layer, timeout: 30),
                fromRemoteDevice: session.device)
            timings["makeMs"] = nowMs() - start
            let events = try await stream.activate()
            timings["activateMs"] = nowMs() - start
            session.lock.lock()
            session.mediaSession = media
            session.stream = stream
            session.lock.unlock()
            Task.detached {
                do {
                    for try await event in events {
                        switch event {
                        case .receivedFirstFrame:
                            session.lock.lock(); session.firstFrameMs = nowMs(); session.lock.unlock()
                            session.record(["event": "firstFrame", "t": nowMs()])
                        case .receivedLastDecodedFrame(let data):
                            session.deliver(frame: data)
                        case .remoteVideoAttributesChanged(let attributes):
                            let summary: [String: Any] = [
                                "ratio": [attributes.ratio.width, attributes.ratio.height],
                                "contentsRect": [attributes.contentsRect.origin.x, attributes.contentsRect.origin.y,
                                                 attributes.contentsRect.size.width, attributes.contentsRect.size.height],
                                "scale": attributes.scaleFactor,
                            ]
                            session.lock.lock(); session.attributes = summary; session.lock.unlock()
                            session.record(["event": "attributes", "t": nowMs(), "attributes": summary])
                        @unknown default:
                            session.record(["event": "unknown", "t": nowMs()])
                        }
                    }
                    session.record(["event": "streamEnded", "t": nowMs()])
                } catch {
                    session.record(["event": "streamError", "t": nowMs(), "error": String(describing: error)])
                }
            }
        }
        if case .failure(let error) = result { return failure(error, timings) }
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            session.lock.lock(); let first = session.firstFrameMs; session.lock.unlock()
            if let first {
                timings["firstFrameMs"] = first - start
                break
            }
            usleep(2_000)
        }
        session.lock.lock()
        timings["attributes"] = session.attributes ?? NSNull()
        timings["events"] = session.events
        session.lock.unlock()
        timings["ok"] = timings["firstFrameMs"] != nil
        if timings["firstFrameMs"] == nil { timings["error"] = "no first frame within \(timeoutMs) ms" }
        return json(timings)
    } catch {
        return failure(error)
    }
}

/// Asks for the newest decoded frame and writes it to `path` (PNG when CoreDevice hands back an image, otherwise the
/// raw bytes beside it). `{"ok":true,"ms":..,"bytes":..,"format":..,"width":..,"height":..,"path":..}`
@_cdecl("iu_cd_stream_frame")
public func iu_cd_stream_frame(_ handle: Int32, _ pathC: UnsafePointer<CChar>, _ timeoutMs: Int32) -> UnsafeMutablePointer<CChar> {
    let path = String(cString: pathC)
    let start = nowMs()
    do {
        let session = try session(handle)
        session.lock.lock(); let stream = session.stream; session.lock.unlock()
        guard let stream else { throw ShimError("stream not started") }
        let result = blocking { () -> Data in
            try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    try await withCheckedThrowingContinuation { continuation in
                        session.lock.lock(); session.pendingFrame = continuation; session.lock.unlock()
                        Task { await stream.requestLastDecodedFrame() }
                    }
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
                    session.lock.lock()
                    let continuation = session.pendingFrame
                    session.pendingFrame = nil
                    session.lock.unlock()
                    continuation?.resume(throwing: ShimError("no frame within \(timeoutMs) ms"))
                    throw ShimError("timeout")
                }
                let data = try await group.next()!
                group.cancelAll()
                return data
            }
        }
        let data: Data
        switch result {
        case .success(let value): data = value
        case .failure(let error): return failure(error, ["ms": nowMs() - start])
        }
        let ms = nowMs() - start
        var out: [String: Any] = ["ok": true, "ms": ms, "bytes": data.count]
        let header = [UInt8](data.prefix(16))
        out["head"] = header.map { String(format: "%02x", $0) }.joined()
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let type = CGImageSourceGetType(source) as String?,
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            out["format"] = type
            out["width"] = image.width
            out["height"] = image.height
            let url = URL(fileURLWithPath: path) as CFURL
            if let destination = CGImageDestinationCreateWithURL(url, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, image, nil)
                CGImageDestinationFinalize(destination)
            }
            out["path"] = path
        } else {
            let raw = path + ".bin"
            try data.write(to: URL(fileURLWithPath: raw))
            out["format"] = "raw"
            out["path"] = raw
        }
        return json(out)
    } catch {
        return failure(error, ["ms": nowMs() - start])
    }
}

/// Stops the stream. `{"ok":true,"ms":..,"events":[...]}`
@_cdecl("iu_cd_stream_stop")
public func iu_cd_stream_stop(_ handle: Int32) -> UnsafeMutablePointer<CChar> {
    let start = nowMs()
    do {
        let session = try session(handle)
        session.lock.lock(); let stream = session.stream; session.stream = nil; session.lock.unlock()
        if let stream { _ = blocking { await stream.invalidate() } }
        session.lock.lock(); let events = session.events; session.lock.unlock()
        return json(["ok": true, "ms": nowMs() - start, "events": events])
    } catch {
        return failure(error)
    }
}

/// One touch event. phase 0 = down, 1 = move, 2 = up. x and y are as CoreDevice's digitizer takes them
/// (unit square of the screen, top-left origin). `{"ok":true,"ms":..}` (ms includes fetching the digitizer once).
@_cdecl("iu_cd_touch")
public func iu_cd_touch(_ handle: Int32, _ x: Double, _ y: Double, _ phase: Int32) -> UnsafeMutablePointer<CChar> {
    let start = nowMs()
    do {
        let session = try session(handle)
        session.lock.lock(); var digitizer = session.digitizer; session.lock.unlock()
        if digitizer == nil {
            switch blocking({ try await session.device.getImplementation(for: CapabilityStaticMember<HIDDeviceCapability>.digitizer) }) {
            case .success(let value): digitizer = value
            case .failure(let error): return failure(error, ["ms": nowMs() - start, "stage": "getImplementation(digitizer)"])
            }
            session.lock.lock(); session.digitizer = digitizer; session.lock.unlock()
        }
        let type: DigitizerEventType = phase == 0 ? .start : (phase == 1 ? .position : .end)
        try digitizer!.send(pointOne: DigitizerPoint(x: x, y: y), pointTwo: nil, eventType: type, edge: .none,
                            target: .mainScreen)
        digitizer!.sendBarrier()
        return json(["ok": true, "ms": nowMs() - start])
    } catch {
        return failure(error, ["ms": nowMs() - start])
    }
}

/// A hardware button by HID usage (page 0x0C consumer: 0x40 menu/home, 0x30 power/lock, 0xE9 volume up,
/// 0xEA volume down). `{"ok":true,"ms":..}`
@_cdecl("iu_cd_button")
public func iu_cd_button(_ handle: Int32, _ page: Int32, _ usage: Int32, _ down: Int32) -> UnsafeMutablePointer<CChar> {
    let start = nowMs()
    do {
        let session = try session(handle)
        session.lock.lock(); var button = session.button; session.lock.unlock()
        if button == nil {
            switch blocking({ try await session.device.getImplementation(for: CapabilityStaticMember<HIDDeviceCapability>.button) }) {
            case .success(let value): button = value
            case .failure(let error): return failure(error, ["ms": nowMs() - start, "stage": "getImplementation(button)"])
            }
            session.lock.lock(); session.button = button; session.lock.unlock()
        }
        try button!.sendCustomButton(usagePage: Int(page), usageCode: Int(usage), state: down != 0 ? .down : .up)
        button!.sendBarrier()
        return json(["ok": true, "ms": nowMs() - start])
    } catch {
        return failure(error, ["ms": nowMs() - start])
    }
}

/// A keyboard key by HID keyboard usage (page 0x07). `{"ok":true,"ms":..}`
@_cdecl("iu_cd_key")
public func iu_cd_key(_ handle: Int32, _ usage: Int32, _ down: Int32) -> UnsafeMutablePointer<CChar> {
    let start = nowMs()
    do {
        let session = try session(handle)
        session.lock.lock(); var keyboard = session.keyboard; session.lock.unlock()
        if keyboard == nil {
            switch blocking({ try await session.device.getImplementation(for: CapabilityStaticMember<HIDDeviceCapability>.keyboard) }) {
            case .success(let value): keyboard = value
            case .failure(let error): return failure(error, ["ms": nowMs() - start, "stage": "getImplementation(keyboard)"])
            }
            session.lock.lock(); session.keyboard = keyboard; session.lock.unlock()
        }
        try keyboard!.send(key: HIDKeyboardUsageCode(rawValue: UInt16(usage)), state: down != 0 ? .down : .up)
        keyboard!.sendBarrier()
        return json(["ok": true, "ms": nowMs() - start])
    } catch {
        return failure(error, ["ms": nowMs() - start])
    }
}

/// Share of pixels that differ between two image files, on a 90 x 195 grayscale thumbnail (threshold 24/255),
/// skipping the top 6% (the status bar clock). -1 when either file does not decode.
@_cdecl("iu_cd_image_diff")
public func iu_cd_image_diff(_ aC: UnsafePointer<CChar>, _ bC: UnsafePointer<CChar>) -> Double {
    func thumb(_ path: String) -> [UInt8]? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let width = 90, height = 195
        var pixels = [UInt8](repeating: 0, count: width * height)
        let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? pixels : nil
    }
    guard let a = thumb(String(cString: aC)), let b = thumb(String(cString: bC)) else { return -1 }
    let width = 90, height = 195, skip = Int(Double(height) * 0.06)
    var differing = 0, total = 0
    // CGContext rows run bottom-up in memory order here; the status bar is the last `skip` rows.
    for row in 0..<(height - skip) {
        for column in 0..<width {
            let i = row * width + column
            total += 1
            if abs(Int(a[i]) - Int(b[i])) > 24 { differing += 1 }
        }
    }
    return Double(differing) / Double(total)
}

@_cdecl("iu_cd_close")
public func iu_cd_close(_ handle: Int32) {
    sessionsLock.lock(); let session = sessions.removeValue(forKey: Int(handle)); sessionsLock.unlock()
    if let stream = session?.stream { _ = blocking { await stream.invalidate() } }
}
