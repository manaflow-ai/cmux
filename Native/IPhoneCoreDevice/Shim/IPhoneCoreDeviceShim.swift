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
import Darwin
import Foundation
import ImageIO
import QuartzCore
import CoreMedia
import CoreVideo
import VideoToolbox

/// Bumped when a C signature or a JSON shape changes; the host refuses a shim whose version it does not know.
private let shimABIVersion: Int32 = 2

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

// MARK: - Route 1: our own RTP receiver (no AVConference decode, no entitlement)
//
// The high-level stream (iu_cd_stream_start above) negotiates and tells the phone to send, but the decode runs in
// avconferenced, which refuses an unentitled client (`vcMediaStreamSetSessionConfig failed authorization check`).
// The generated stream config shows the media is plaintext over the trusted tunnel: SRTPCipherSuite 0, zero-length
// media key, IsVideoProtected 0, TransportProtocolType 2 (TCP), HEVC (payload 100 / codec 102). So we do the receive
// ourselves: negotiate in-process (AVCMediaStreamNegotiator, the same object CoreDevice uses before the hand-off),
// open our own TCP socket on the tunnel, call RemoteDevice.startMediaStream pointing the phone at our socket, then
// read RTP (RFC 4571 framing over TCP), depacketize HEVC (RFC 7798) and decode with VideoToolbox in our process.

/// Finds our local IPv6 address on the tunnel: the one sharing the phone's /64 that is not the phone's, plus the
/// interface scope id. Returns (ip, scopeID) or nil.
private func tunnelLocalAddress(phoneIP: String) -> (String, UInt32)? {
    var phone = in6_addr()
    guard inet_pton(AF_INET6, phoneIP, &phone) == 1 else { return nil }
    var ifap: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifap) == 0 else { return nil }
    defer { freeifaddrs(ifap) }
    var cursor = ifap
    while let ptr = cursor {
        let ifa = ptr.pointee
        cursor = ifa.ifa_next
        guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET6) else { continue }
        let name = String(cString: ifa.ifa_name)
        guard name.hasPrefix("utun") else { continue }
        var local = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
        let samePrefix = withUnsafeBytes(of: &local.__u6_addr) { l in
            withUnsafeBytes(of: &phone.__u6_addr) { p in
                memcmp(l.baseAddress, p.baseAddress, 8) == 0   // same /64
            }
        }
        let equal = withUnsafeBytes(of: &local.__u6_addr) { l in
            withUnsafeBytes(of: &phone.__u6_addr) { p in
                memcmp(l.baseAddress, p.baseAddress, 16) == 0
            }
        }
        if samePrefix && !equal {
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            inet_ntop(AF_INET6, &local, &buf, socklen_t(INET6_ADDRSTRLEN))
            return (String(cString: buf), if_nametoindex(ifa.ifa_name))
        }
    }
    return nil
}

private func makeSockaddr(_ ip: String, port: UInt16, scope: UInt32) -> sockaddr_in6? {
    var addr = sockaddr_in6()
    addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    addr.sin6_family = UInt8(AF_INET6)
    addr.sin6_port = port.bigEndian
    addr.sin6_scope_id = scope
    guard inet_pton(AF_INET6, ip, &addr.sin6_addr) == 1 else { return nil }
    return addr
}

/// Collects HEVC NAL units from RTP and decodes complete access units with VideoToolbox.
private final class HEVCDepacketizer {
    private var vps: [UInt8]?, sps: [UInt8]?, pps: [UInt8]?
    private var format: CMFormatDescription?
    private var session: VTDecompressionSession?
    private var fuBuffer: [UInt8] = []
    private var inFU = false
    private var pending: [[UInt8]] = []   // VCL NALs for the current access unit
    let outDir: String
    var savedFrames = 0
    var decodedFrames = 0
    var wantFrames: Int
    var frameTimestamps: [Double] = []
    var firstDecodeMs: Double?
    let startMs: Double
    var lastImage: CVImageBuffer?
    var decodeLatencies: [Double] = []
    var frameDiffs: [Double] = []
    private var lastThumb: [UInt8]?
    private var submitMs: Double = 0

    init(outDir: String, wantFrames: Int, startMs: Double) {
        self.outDir = outDir; self.wantFrames = wantFrames; self.startMs = startMs
    }

    func handleRTP(_ packet: [UInt8]) {
        guard packet.count >= 12 else { return }
        let cc = Int(packet[0] & 0x0F)
        let hasExt = (packet[0] & 0x10) != 0
        let marker = (packet[1] & 0x80) != 0
        var offset = 12 + cc * 4
        if hasExt {
            guard packet.count >= offset + 4 else { return }
            let extLen = (Int(packet[offset + 2]) << 8 | Int(packet[offset + 3]))
            offset += 4 + extLen * 4
        }
        guard offset < packet.count else { return }
        let payload = Array(packet[offset...])
        depacketize(payload)
        if marker { flushAccessUnit() }
    }

    private func depacketize(_ payload: [UInt8]) {
        guard payload.count >= 2 else { return }
        let nalType = (payload[0] >> 1) & 0x3F
        switch nalType {
        case 48:   // Aggregation Packet: 2-byte PayloadHdr then {16-bit size, NAL}*
            var i = 2
            while i + 2 <= payload.count {
                let size = Int(payload[i]) << 8 | Int(payload[i + 1]); i += 2
                guard i + size <= payload.count, size > 0 else { break }
                addNAL(Array(payload[i..<i + size])); i += size
            }
        case 49:   // Fragmentation Unit: PayloadHdr(2) + FU header(1)
            guard payload.count >= 3 else { return }
            let start = (payload[2] & 0x80) != 0
            let end = (payload[2] & 0x40) != 0
            let fuType = payload[2] & 0x3F
            if start {
                let h0 = (payload[0] & 0x81) | (fuType << 1)
                fuBuffer = [h0, payload[1]]
                inFU = true
            }
            if inFU { fuBuffer.append(contentsOf: payload[3...]) }
            if end && inFU { addNAL(fuBuffer); fuBuffer = []; inFU = false }
        default:   // single NAL unit packet
            addNAL(payload)
        }
    }

    private func addNAL(_ nal: [UInt8]) {
        guard nal.count >= 2 else { return }
        let type = (nal[0] >> 1) & 0x3F
        switch type {
        case 32: vps = nal; rebuildFormat()
        case 33: sps = nal; rebuildFormat()
        case 34: pps = nal; rebuildFormat()
        case 0...31: pending.append(nal)   // VCL
        default: break                      // SEI etc.
        }
    }

    private func rebuildFormat() {
        guard let vps, let sps, let pps else { return }
        var fmt: CMFormatDescription?
        let status = vps.withUnsafeBufferPointer { v in
            sps.withUnsafeBufferPointer { s in
                pps.withUnsafeBufferPointer { p -> OSStatus in
                    let ptrs: [UnsafePointer<UInt8>] = [v.baseAddress!, s.baseAddress!, p.baseAddress!]
                    let sizes: [Int] = [v.count, s.count, p.count]
                    return ptrs.withUnsafeBufferPointer { pp in
                        sizes.withUnsafeBufferPointer { ss in
                            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: kCFAllocatorDefault, parameterSetCount: 3,
                                parameterSetPointers: pp.baseAddress!, parameterSetSizes: ss.baseAddress!,
                                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
                        }
                    }
                }
            }
        }
        if status == noErr, let fmt {
            format = fmt
            if let s = session { VTDecompressionSessionInvalidate(s) }; session = nil   // rebuild on next decode
        }
    }

    private func ensureSession() -> Bool {
        if session != nil { return true }
        guard let format else { return false }
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var sess: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format,
            decoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &sess)
        if status == noErr { session = sess; return true }
        return false
    }

    private func flushAccessUnit() {
        defer { pending = [] }
        guard !pending.isEmpty, ensureSession(), let session else { return }
        // Build AVCC/HVCC elementary stream: 4-byte big-endian length prefix per NAL.
        var data = [UInt8]()
        for nal in pending {
            let n = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: n) { data.append(contentsOf: $0) }
            data.append(contentsOf: nal)
        }
        var block: CMBlockBuffer?
        let total = data.count
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: total, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: total, flags: 0, blockBufferOut: &block) == noErr,
            let block else { return }
        _ = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: total) }
        var sample: CMSampleBuffer?
        var sizeArr = [total]
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &sizeArr, sampleBufferOut: &sample) == noErr,
            let sample else { return }
        var outFlags = VTDecodeInfoFlags()
        submitMs = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
        // Synchronous decode: the handler runs before this returns, so submit->decoded is the decode latency.
        VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [],
            infoFlagsOut: &outFlags,
            outputHandler: { [weak self] status, _, imageBuffer, _, _ in
                guard let self, status == noErr, let imageBuffer else { return }
                self.onDecoded(imageBuffer)
            })
    }

    private func onDecoded(_ image: CVImageBuffer) {
        decodedFrames += 1
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
        frameTimestamps.append(now)
        if firstDecodeMs == nil { firstDecodeMs = now - startMs }
        decodeLatencies.append(now - submitMs)
        frameDiffs.append(changeFromLast(image))
        lastImage = image
        if savedFrames < wantFrames {
            var cg: CGImage?
            VTCreateCGImageFromCVPixelBuffer(image, options: nil, imageOut: &cg)
            if let cg {
                let path = "\(outDir)/raw-frame-\(String(format: "%03d", savedFrames)).png"
                if let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, cg, nil)
                    CGImageDestinationFinalize(dest)
                    savedFrames += 1
                }
            }
        }
    }

    /// Share of a 32x64 sample grid whose green value moved by more than 24/255 since the previous frame.
    private func changeFromLast(_ image: CVImageBuffer) -> Double {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(image) else { return -1 }
        let w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image)
        let row = CVPixelBufferGetBytesPerRow(image)
        let p = base.assumingMemoryBound(to: UInt8.self)
        var thumb = [UInt8](repeating: 0, count: 32 * 64)
        for y in 0..<64 { for x in 0..<32 {
            let px = (x * w / 32) + w / 64, py = (y * h / 64) + h / 128
            thumb[y * 32 + x] = p[py * row + px * 4 + 1]
        } }
        defer { lastThumb = thumb }
        guard let last = lastThumb else { return 0 }
        var moved = 0
        for i in 0..<thumb.count where abs(Int(thumb[i]) - Int(last[i])) > 24 { moved += 1 }
        return Double(moved) / Double(thumb.count)
    }

    func finish() {
        if let session { VTDecompressionSessionInvalidate(session) }
    }
}


/// Reads RFC 4571-framed RTP from `fd` for `durationMs`, depacketizes HEVC, decodes, saves frames, fills `out`.
private func receiveLoop(fd sock: Int32, dir: String, durationMs: Int32, wantFrames: Int32, out: inout [String: Any]) {
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let depack = HEVCDepacketizer(outDir: dir, wantFrames: Int(wantFrames),
                                      startMs: Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000)
        let deadline = Date().addingTimeInterval(Double(durationMs) / 1000)
        var totalBytes = 0, packets = 0, rtcp = 0, gaps = 0
        var lastSeq: Int = -1
        var arrivals: [Double] = []
        var rawDump = Data()
        while Date() < deadline {
            guard let packet = readFramedPacket(sock) else { break }
            totalBytes += packet.count + 2
            packets += 1
            if rawDump.count < 262_144 { rawDump.append(contentsOf: packet) }
            if packet.count >= 2, packet[1] >= 200 && packet[1] <= 206 { rtcp += 1; continue }
            if packet.count >= 4 {
                let seq = Int(packet[2]) << 8 | Int(packet[3])
                if lastSeq >= 0 && seq != (lastSeq + 1) & 0xFFFF { gaps += 1 }
                lastSeq = seq
                if (packet[1] & 0x80) != 0 { arrivals.append(Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000) }
            }
            depack.handleRTP(packet)
        }
        depack.finish()
        try? rawDump.write(to: URL(fileURLWithPath: "\(dir)/raw-rtp.bin"))
        out["bytes"] = totalBytes
        out["packets"] = packets
        out["rtcpPackets"] = rtcp
        out["seqGaps"] = gaps
        out["accessUnits"] = arrivals.count
        out["decodedFrames"] = depack.decodedFrames
        out["savedFrames"] = depack.savedFrames
        out["firstFrameMs"] = depack.firstDecodeMs ?? NSNull()
        out["decodeLatencyMsAvg"] = depack.decodeLatencies.isEmpty ? NSNull() : depack.decodeLatencies.reduce(0, +) / Double(depack.decodeLatencies.count)
        out["decodeLatencyMsMax"] = depack.decodeLatencies.max() ?? NSNull()
        if depack.frameTimestamps.count >= 2 {
            let span = depack.frameTimestamps.last! - depack.frameTimestamps.first!
            out["fps"] = span > 0 ? Double(depack.frameTimestamps.count - 1) / (span / 1000) : NSNull()
        }
        // Frame times (ms since first frame) let the host line decoded frames up with input it sent.
        let t0 = depack.frameTimestamps.first ?? 0
        out["frameTimesMs"] = depack.frameTimestamps.prefix(400).map { ($0 - t0).rounded() }
        out["frameDiffs"] = depack.frameDiffs.prefix(400).map { ($0 * 1000).rounded() / 1000 }
        out["firstFrameUptimeMs"] = t0
}


/// Sends one RFC 4571-framed RTCP Receiver Report (RFC 3550) to nudge the phone's sender into streaming. All report
/// fields are zero (we have received nothing yet); only the SSRCs matter. Plain RTCP derived from the negotiated
/// config, not AVConference internals.
private func sendRTCPReceiverReport(fd: Int32, reporterSSRC: UInt32, reporteeSSRC: UInt32) -> Int {
    var pkt = [UInt8]()
    pkt.append(0x81)        // V=2, P=0, RC=1
    pkt.append(201)         // PT = Receiver Report
    pkt.append(contentsOf: [0x00, 0x07])   // length = 7 (32-bit words - 1)
    withUnsafeBytes(of: reporterSSRC.bigEndian) { pkt.append(contentsOf: $0) }
    withUnsafeBytes(of: reporteeSSRC.bigEndian) { pkt.append(contentsOf: $0) }   // report block: SSRC_1
    pkt.append(contentsOf: [UInt8](repeating: 0, count: 20))   // fraction/cumulative lost, ext seq, jitter, LSR, DLSR
    var framed = [UInt8(pkt.count >> 8), UInt8(pkt.count & 0xFF)]
    framed.append(contentsOf: pkt)
    return framed.withUnsafeBytes { send(fd, $0.baseAddress, framed.count, 0) }
}

/// Reads one RFC 4571 framed RTP packet (2-byte big-endian length prefix) from the socket. Returns nil on EOF/error.
private func readFramedPacket(_ fd: Int32) -> [UInt8]? {
    func readN(_ n: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: n)
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress!.advanced(by: got), n - got, 0) }
            if r <= 0 { return nil }
            got += r
        }
        return buf
    }
    guard let hdr = readN(2) else { return nil }
    let len = Int(hdr[0]) << 8 | Int(hdr[1])
    if len == 0 || len > 2_000_000 { return nil }
    return readN(len)
}

/// Starts a mirrored-primary stream the phone sends to our own socket, decodes it ourselves, and saves frames.
/// `{"ok":bool,"negOfferBytes":..,"startMs":..,"srtpCipher":..,"transport":..,"senderPort":..,"receiverPort":..,
///   "bytes":..,"packets":..,"decodedFrames":..,"savedFrames":..,"firstFrameMs":..,"fps":..,"error":..}`
@_cdecl("iu_cd_raw_stream")
public func iu_cd_raw_stream(_ handle: Int32, _ dirC: UnsafePointer<CChar>, _ durationMs: Int32, _ wantFrames: Int32) -> UnsafeMutablePointer<CChar> {
    let dir = String(cString: dirC)
    let start = nowMs()
    var out: [String: Any] = [:]
    signal(SIGPIPE, SIG_IGN)
    do {
        let session = try session(handle)
        guard let phoneIP = session.device.deviceInfo.tunnelIPAddressString else {
            throw ShimError("no tunnel IP (connect first)")
        }
        out["phoneIP"] = phoneIP
        guard let (localIP, scope) = tunnelLocalAddress(phoneIP: phoneIP) else {
            throw ShimError("no local tunnel address for \(phoneIP)")
        }
        out["localIP"] = localIP

        // Our receiver socket: bind to an ephemeral port on the tunnel, learn the port, announce it to the phone.
        var sock = socket(AF_INET6, SOCK_STREAM, 0)
        guard sock >= 0 else { throw ShimError("socket failed") }
        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        guard var bindAddr = makeSockaddr(localIP, port: 0, scope: scope) else { close(sock); throw ShimError("bad local addr") }
        let bound = withUnsafePointer(to: &bindAddr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        guard bound == 0 else { close(sock); throw ShimError("bind failed errno \(errno)") }
        var nameAddr = sockaddr_in6(); var nameLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &nameAddr) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &nameLen) } }
        let receiverPort = UInt16(bigEndian: nameAddr.sin6_port)
        out["receiverPort"] = receiverPort
        // With the receiverIP variant the phone may be the TCP client: listen first so its connect lands.
        guard listen(sock, 4) == 0 else { close(sock); throw ShimError("listen failed errno \(errno)") }

        // In-process negotiator offer (AVConference), mode 5 = mirrored screen, TCP + LAN, as CoreDevice itself does.
        let options: [CFString: Any] = [
            "AVCMediaStreamNegotiatorAccessNetworkType" as CFString: 1,
            "AVCMediaStreamNegotiatorTransportProtocolType" as CFString: 2,
        ]
        guard let neg = iu_avc_negotiator_create(5, options as CFDictionary) else {
            close(sock); throw ShimError("AVCMediaStreamNegotiator unavailable")
        }
        defer { iu_avc_negotiator_release(neg) }
        guard let offerCF = iu_avc_negotiator_offer(neg) else { close(sock); throw ShimError("createOffer failed") }
        let offer = offerCF.takeRetainedValue() as Data
        out["negOfferBytes"] = offer.count

        // Built with the framework's own CodableValue.init(Any) so the private enum's layout stays its business.
        var streamOptions: [String: CodableValue] = [:]
        streamOptions["AVCMediaStreamNegotiatorAccessNetworkType"] = CodableValue(1 as Int)
        streamOptions["AVCMediaStreamNegotiatorTransportProtocolType"] = CodableValue(2 as Int)
        streamOptions["avcMediaStreamOptionClientSessionID"] = CodableValue(UUID())
        out["optionCount"] = streamOptions.count
        let request = DeviceMediaStream.StartRequest(
            timeout: 30, type: .video, direction: .output, negotiatorOffer: offer, clientSupportedFeatures: 140,
            receiverIP: localIP, receiverPort: receiverPort,
            options: streamOptions)
        let startResult = blocking { try await session.device.startMediaStream(with: request) }
        let response: DeviceMediaStream.StartResponse
        switch startResult {
        case .success(let r): response = r
        case .failure(let e): close(sock); return failure(e, out)
        }
        let senderIP = response.connection.sender.ipv6Address
        let senderPort = response.connection.sender.port
        out["senderPort"] = senderPort
        out["srtpCipher"] = response.connection.streamConfig.SRTPCipherSuite
        out["transport"] = response.connection.streamConfig.TransportProtocolType
        out["rxPayloadType"] = response.connection.streamConfig.RxPayloadType
        let localSSRC = response.connection.streamConfig.LocalSSRC
        let remoteSSRC = response.connection.streamConfig.RemoteSSRC
        out["localSSRC"] = localSSRC
        out["remoteSSRC"] = remoteSSRC
        out["startMs"] = nowMs() - start
        _ = iu_avc_negotiator_set_answer(neg, response.negotiatorAnswer as CFData)

        // Two ways the media path can come up: the phone dials our listening socket, or we dial its sender. Try both
        // at once and retry the dial, because the phone opens its sender listener a beat after startMediaStream returns
        // (a single immediate connect raced ahead of it and got ECONNREFUSED).
        var dataFD: Int32 = -1
        let s2 = socket(AF_INET6, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(s2, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s2, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
        if var b2 = makeSockaddr(localIP, port: receiverPort, scope: scope) {
            _ = withUnsafePointer(to: &b2) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s2, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        }
        guard var remote = makeSockaddr(senderIP, port: senderPort, scope: scope) else { close(sock); close(s2); throw ShimError("bad sender addr") }
        let connStart = nowMs()
        var dialErr: Int32 = 0
        while nowMs() - connStart < 6000 && dataFD < 0 {
            var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 100) > 0 {
                dataFD = accept(sock, nil, nil)
                if dataFD >= 0 { out["mode"] = "phoneDialsUs"; close(s2); break }
            }
            let c = withUnsafePointer(to: &remote) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s2, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
            if c == 0 { dataFD = s2; out["mode"] = "weDialPhone"; break }
            dialErr = errno
            if dialErr != ECONNREFUSED && dialErr != EINPROGRESS && dialErr != EALREADY && dialErr != EISCONN { break }
            if dialErr == EISCONN { dataFD = s2; out["mode"] = "weDialPhone"; break }
            usleep(100_000)
        }
        out["dialWaitMs"] = nowMs() - connStart
        guard dataFD >= 0 else { close(sock); close(s2); throw ShimError("no media connection in 6 s (last dial errno \(dialErr))") }
        close(sock)
        sock = dataFD
        var nosig: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        let rr = sendRTCPReceiverReport(fd: sock, reporterSSRC: localSSRC, reporteeSSRC: remoteSSRC)
        out["rtcpSent"] = rr

        receiveLoop(fd: sock, dir: dir, durationMs: durationMs, wantFrames: wantFrames, out: &out)
        _ = blocking { _ = try await session.device.stopMediaStream(with: DeviceMediaStream.StopRequest(stopAll: true, identifiers: nil)) }
        close(sock)
        out["ok"] = (out["decodedFrames"] as? Int ?? 0) > 0
        return json(out)
    } catch {
        return failure(error, out)
    }
}

/// Our process's TCP sockets connected to `phoneIP` whose next bytes look like RFC 4571-framed RTP (a 2-byte length,
/// then version 2). Found by peeking only, so nothing is consumed from sockets that are not the media stream.
private func findMediaSocket(phoneIP: String, log: inout [[String: Any]]) -> (Int32, Int)? {
    var phone = in6_addr()
    guard inet_pton(AF_INET6, phoneIP, &phone) == 1 else { return nil }
    var best: Int32 = -1, bestQueued = 0, candidates = 0
    for fd in Int32(0)..<Int32(1024) {
        var type: Int32 = 0; var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &len) == 0, type == SOCK_STREAM else { continue }
        var peer = sockaddr_in6(); var plen = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let ok = withUnsafeMutablePointer(to: &peer) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &plen) } }
        guard ok == 0, peer.sin6_family == UInt8(AF_INET6) else { continue }
        var a = peer.sin6_addr
        let same = withUnsafeBytes(of: &a) { x in withUnsafeBytes(of: &phone) { y in memcmp(x.baseAddress, y.baseAddress, 16) == 0 } }
        guard same else { continue }
        candidates += 1
        var queued: Int32 = 0
        _ = ioctl(fd, 0x4004667F, &queued)  // FIONREAD
        let pport = Int(UInt16(bigEndian: peer.sin6_port))
        log.append(["fd": fd, "peerPort": pport, "queued": Int(queued)])
        if pport == 63450 { continue }   // the Mercury control tunnel, not media
        if best < 0 || Int(queued) > bestQueued { bestQueued = Int(queued); best = fd }
    }
    return best >= 0 ? (best, candidates) : nil
}

/// Route 1b: let CoreDevice's own high-level path negotiate, start and connect the stream (side channel included),
/// then take the connected media socket in our process and read and decode it ourselves; avconferenced, which
/// refuses our process, never gets frames to decode. Same JSON as iu_cd_raw_stream plus "mode":"piggyback".
@_cdecl("iu_cd_piggy_stream")
public func iu_cd_piggy_stream(_ handle: Int32, _ dirC: UnsafePointer<CChar>, _ durationMs: Int32, _ wantFrames: Int32) -> UnsafeMutablePointer<CChar> {
    let dir = String(cString: dirC)
    let start = nowMs()
    var out: [String: Any] = ["mode": "piggyback"]
    do {
        let session = try session(handle)
        guard let phoneIP = session.device.deviceInfo.tunnelIPAddressString else { throw ShimError("no tunnel IP") }
        out["phoneIP"] = phoneIP
        // Kick off the high-level stream on a worker; it returns after its own first-frame wait, which never
        // succeeds here (avconferenced refuses), so poll for the socket meanwhile.
        DispatchQueue.global().async { let r = iu_cd_stream_start(handle, 30000); free(r) }
        var found: (Int32, Int)?
        var sockLog: [[String: Any]] = []
        let scanDeadline = Date().addingTimeInterval(Double(durationMs) / 1000)
        while Date() < scanDeadline {
            sockLog = []
            if let f = findMediaSocket(phoneIP: phoneIP, log: &sockLog) { found = f; break }
            usleep(20_000)
        }
        out["sockets"] = sockLog
        guard let (fd, candidates) = found else { out["ok"] = false; out["note"] = "no media socket (only the control tunnel) ever appeared"; return json(out) }
        out["foundMs"] = nowMs() - start
        out["socketCandidates"] = candidates
        let mine = dup(fd)
        let remaining = max(2000, durationMs - Int32(nowMs() - start))
        receiveLoop(fd: mine, dir: dir, durationMs: remaining, wantFrames: wantFrames, out: &out)
        close(mine)
        out["ok"] = (out["decodedFrames"] as? Int ?? 0) > 0
        return json(out)
    } catch {
        return failure(error, out)
    }
}
