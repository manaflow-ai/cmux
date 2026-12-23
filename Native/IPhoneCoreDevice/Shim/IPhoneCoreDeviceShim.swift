// The iPhone Cable shim: the only code that calls Xcode's private CoreDevice frameworks. It is built against the
// hand-written interfaces in ../Stubs with `-undefined dynamic_lookup`, so it binds to whatever CoreDevice is installed
// when `cmux-iphone-cable` (../Helper) dlopens it after CoreDevice. A missing or renamed symbol makes that dlopen fail
// with the symbol's name, which the helper reports as incompatible: the app then says Cable is unavailable and
// Automatic uses Bluetooth. Nothing here is exported but the C functions below; each takes and returns plain C values
// or JSON (UTF-8, malloc'd, freed with iu_cd_free).
//
// Input, and the screen as stills over the open session (`iu_cd_screenshot`): no live video, whose receiver needs an
// entitlement only Apple's own apps hold (plans/cmux-next/iphone-wired-stream.md).

import CoreDevice
import CoreDeviceProtocols
import CoreDeviceUtilities
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Bumped when a C signature or a JSON shape changes; the helper refuses a shim whose version it does not know.
/// 2: `iu_cd_touch` takes the edge; the stream and image functions are gone. 3: `iu_cd_screenshot`.
/// 4: `iu_cd_touch` takes whether to send a barrier after the event.
private let shimABIVersion: Int32 = 4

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

/// Runs async work to completion from a C caller's thread. The caller is never the main thread: the helper keeps the
/// main run loop turning (CoreDevice delivers some callbacks on the main queue) and calls from a worker thread.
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
    for (_, device) in manager.devices {
        let info = device.deviceInfo
        if info.udid?.caseInsensitiveCompare(udid) == .orderedSame
            || info.identifier.uuidString.caseInsensitiveCompare(udid) == .orderedSame {
            return device
        }
    }
    throw ShimError("no CoreDevice device with udid \(udid)")
}

// MARK: - Session

/// One phone: its CoreDevice handle and its HID implementations once fetched (the first fetch is most of a first
/// send's 120-260 ms, so a session lives as long as the helper keeps it).
private final class Session: @unchecked Sendable {
    let device: RemoteDevice
    let lock = NSLock()
    var digitizer: (any HIDDigitizer)?
    var button: (any HIDButton)?
    var keyboard: (any HIDKeyboard)?
    var screenshot: (any CaptureScreenshotProtocol)?

    init(device: RemoteDevice) { self.device = device }
}

private var sessions: [Int: Session] = [:]
private var nextSessionID = 1
private let sessionsLock = NSLock()

private func session(_ handle: Int32) throws -> Session {
    sessionsLock.lock(); defer { sessionsLock.unlock() }
    guard let session = sessions[Int(handle)] else { throw ShimError("no session \(handle)") }
    return session
}

/// `get` once per session: the session's cached implementation, else CoreDevice's (then cached).
private func implementation<T>(_ session: Session, _ keyPath: ReferenceWritableKeyPath<Session, T?>, stage: String,
                               _ fetch: @escaping () async throws -> T) throws -> T {
    session.lock.lock(); let cached = session[keyPath: keyPath]; session.lock.unlock()
    if let cached { return cached }
    switch blocking(fetch) {
    case .success(let value):
        session.lock.lock(); session[keyPath: keyPath] = value; session.lock.unlock()
        return value
    case .failure(let error):
        throw ShimError("\(stage): \(error)")
    }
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
    case .failure(let error): return failure(error, ["ms": nowMs() - start])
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
        sessions[id] = Session(device: device)
        sessionsLock.unlock()
        return json(["ok": true, "session": id, "ms": nowMs() - start])
    case .failure(let error):
        return failure(error, ["ms": nowMs() - start])
    }
}

/// One touch event. phase 0 = down, 1 = move, 2 = up. x and y are the unit square of the screen, top-left origin.
/// edge 0 = none, 1 = top, 2 = bottom, 3 = left, 4 = right: a gesture that starts at an edge carries it on every event,
/// so the phone reads it as the system's edge swipe (the bottom edge's swipe up: Home, the app switcher).
/// barrier 1 flushes the phone's input queue behind the event (`sendBarrier`), 0 sends the event alone.
/// `{"ok":true,"ms":..,"send_ms":..,"barrier_ms":..}` (ms includes fetching the digitizer once per session).
@_cdecl("iu_cd_touch")
public func iu_cd_touch(_ handle: Int32, _ x: Double, _ y: Double, _ phase: Int32, _ edge: Int32, _ barrier: Int32)
    -> UnsafeMutablePointer<CChar> {
    let start = nowMs()
    do {
        let session = try session(handle)
        let digitizer = try implementation(session, \.digitizer, stage: "getImplementation(digitizer)") {
            try await session.device.getImplementation(for: CapabilityStaticMember<HIDDeviceCapability>.digitizer)
        }
        let type: DigitizerEventType = phase == 0 ? .start : (phase == 1 ? .position : .end)
        let side: DigitizerEdge = switch edge {
        case 1: .top
        case 2: .bottom
        case 3: .left
        case 4: .right
        default: .none
        }
        let sendStart = nowMs()
        try digitizer.send(pointOne: DigitizerPoint(x: x, y: y), pointTwo: nil, eventType: type, edge: side, target: .mainScreen)
        let barrierStart = nowMs()
        if barrier != 0 { digitizer.sendBarrier() }
        let end = nowMs()
        return json(["ok": true, "ms": end - start, "send_ms": barrierStart - sendStart, "barrier_ms": end - barrierStart])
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
        let button = try implementation(session, \.button, stage: "getImplementation(button)") {
            try await session.device.getImplementation(for: CapabilityStaticMember<HIDDeviceCapability>.button)
        }
        try button.sendCustomButton(usagePage: Int(page), usageCode: Int(usage), state: down != 0 ? .down : .up)
        button.sendBarrier()
        return json(["ok": true, "ms": nowMs() - start])
    } catch {
        return failure(error, ["ms": nowMs() - start])
    }
}

/// A keyboard key by HID keyboard usage (page 0x07; modifiers are their own keys, 0xE0-0xE7). `{"ok":true,"ms":..}`
@_cdecl("iu_cd_key")
public func iu_cd_key(_ handle: Int32, _ usage: Int32, _ down: Int32) -> UnsafeMutablePointer<CChar> {
    let start = nowMs()
    do {
        let session = try session(handle)
        let keyboard = try implementation(session, \.keyboard, stage: "getImplementation(keyboard)") {
            try await session.device.getImplementation(for: CapabilityStaticMember<HIDDeviceCapability>.keyboard)
        }
        try keyboard.send(key: HIDKeyboardUsageCode(rawValue: UInt16(usage)), state: down != 0 ? .down : .up)
        keyboard.sendBarrier()
        return json(["ok": true, "ms": nowMs() - start])
    } catch {
        return failure(error, ["ms": nowMs() - start])
    }
}

/// A still of the screen as a PNG at `path`, through the session's open connection (no devicectl process).
/// `display` names the display (NULL or empty: the main one).
/// `{"ok":true,"ms":..,"capture_ms":..,"width":..,"height":..}` (ms includes fetching the capability once per session).
@_cdecl("iu_cd_screenshot")
public func iu_cd_screenshot(_ handle: Int32, _ displayC: UnsafePointer<CChar>?, _ pathC: UnsafePointer<CChar>)
    -> UnsafeMutablePointer<CChar> {
    let start = nowMs()
    let path = String(cString: pathC)
    let display = displayC.map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
    do {
        let session = try session(handle)
        let capture = try implementation(session, \.screenshot, stage: "getImplementation(captureScreenshot)") {
            try await session.device.getImplementation(for: CapabilityStaticMember<CaptureScreenshotCapability>.captureScreenshot)
        }
        let captureStart = nowMs()
        let image = try blocking { try await capture.takeScreenshot(displayUniqueID: display, format: .png).image }.get()
        let captureMs = nowMs() - captureStart
        let url = URL(fileURLWithPath: path) as CFURL
        guard let destination = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) else {
            throw ShimError("cannot write \(path)")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ShimError("cannot write \(path)") }
        return json(["ok": true, "ms": nowMs() - start, "capture_ms": captureMs, "width": image.width, "height": image.height])
    } catch {
        return failure(error, ["ms": nowMs() - start])
    }
}

@_cdecl("iu_cd_close")
public func iu_cd_close(_ handle: Int32) {
    sessionsLock.lock(); sessions.removeValue(forKey: Int(handle)); sessionsLock.unlock()
}
