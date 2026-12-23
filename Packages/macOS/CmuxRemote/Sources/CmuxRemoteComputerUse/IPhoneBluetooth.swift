// SPDX-License-Identifier: GPL-3.0-or-later
import CmuxRemoteWire
import Foundation
import os

private let logger = Logger(subsystem: "com.cmuxterm.remote", category: "iphone-bluetooth")

/// The iPhone Use `bluetooth` driver's parts that need a system grant, served by the Computer Use worker so
/// the Bluetooth and Camera grants are cmux Remote's, asked once beside Screen Recording and Accessibility:
/// the Mac as a Bluetooth keyboard and pointer (``ClassicHIDDevice``) and the wired phone's screen capture
/// device (``IPhoneScreenCapture``). The app sends control lines of type `iphone-bluetooth` (`remote-host-call
/// computer_use.iphone_bluetooth`); it plans every input (cmux-phone-core's `bluetooth_hid_plan`) and reads the
/// phone's lockdown values, this side only publishes the record, connects, writes the reports and captures.
///
/// Ops:
/// - `start {record}`: publishes the HID record (hex, bluetoothd's form) once; later starts answer at once.
/// - `connect {address}`: opens the HID channels to a paired phone; answers `connected` after at most 4 s.
/// - `write {address, steps: [{report, after_ms}]}`: writes the reports in order to `address`'s phone, waiting
///   `after_ms` after each (the gesture's own timing, kept here so the app's round trips never stretch a press). With
///   no `address` (an app from before addressed writes) they go to the one linked phone, refused when two are linked.
/// - `capture {udid, device_name, path}`: a PNG of the phone's screen from its capture device.
final class IPhoneBluetooth: @unchecked Sendable { // crash-allow: `link` and `capture` guard their own state; `started` and `waiting` are behind `lock`
    enum Failure: Error, CustomStringConvertible, Equatable {
        case unavailable
        case permission(String)
        case notConnected
        case noFrame
        case badRequest(String)
        case failed(String)

        var code: String {
            switch self {
            case .unavailable: "bluetooth_unavailable"
            case .permission: "permission"
            case .notConnected: "bluetooth_not_connected"
            case .noFrame: "capture_no_frame"
            case .badRequest: "bad_request"
            case .failed: "failed"
            }
        }

        var description: String {
            switch self {
            case .unavailable: "this Mac's Bluetooth cannot act as a keyboard and pointer"
            case .permission(let what): "\(what) permission is not granted to the cmux Helper"
            case .notConnected: "no Bluetooth HID channel to the iPhone is open"
            case .noFrame: "the iPhone's capture device gave no frame"
            case .badRequest(let why): why
            case .failed(let why): why
            }
        }
    }

    /// Longest wait between two reports of one gesture (a long press is a few seconds).
    static let maxStepMilliseconds = 10_000
    /// Longest whole write: the daemon gives one host call 20 s (remote_host/unix.rs CALL_TIMEOUT).
    static let maxTotalMilliseconds = 15_000
    /// Most reports in one write (a long swipe's path is a few hundred).
    static let maxSteps = 4_000
    /// Longest report: the HIDP header, the id and the 8-byte pointer body.
    static let maxReportBytes = 16

    private let link = ClassicHIDDevice()
    private let capture = IPhoneScreenCapture()
    private let lock = NSLock()
    private var started = false
    /// Phones asked for that no link reaches yet (by address): this Mac is discoverable while there is one.
    private var waiting: Set<String> = []

    func handle(_ request: [String: Any]) async -> Result<[String: Any], Failure> {
        switch request["op"] as? String {
        case "start":
            guard let hex = request["record"] as? String, let record = RemoteWire.unhex(hex), !record.isEmpty else {
                return .failure(.badRequest("start needs the record as hex"))
            }
            return await start(record)
        case "connect":
            guard let address = request["address"] as? String, Self.isAddress(address) else {
                return .failure(.badRequest("connect needs a Bluetooth address"))
            }
            return .success(["connected": await connect(address)])
        case "write":
            guard let raw = request["steps"] as? [[String: Any]] else { return .failure(.badRequest("write needs steps")) }
            let address = request["address"] as? String
            if let address, !Self.isAddress(address) { return .failure(.badRequest("write needs a Bluetooth address")) }
            switch Self.steps(raw) {
            case .success(let steps): return await write(steps, to: address)
            case .failure(let failure): return .failure(failure)
            }
        case "capture":
            guard let udid = request["udid"] as? String, !udid.isEmpty,
                  let name = request["device_name"] as? String, !name.isEmpty,
                  let path = request["path"] as? String, path.hasPrefix("/") else {
                return .failure(.badRequest("capture needs udid, device_name and an absolute path"))
            }
            return await screenshot(udid: udid, name: name, to: URL(fileURLWithPath: path))
        case let op: return .failure(.badRequest("unknown iphone-bluetooth op \(op ?? "nil")"))
        }
    }

    struct Step: Equatable, Sendable {
        var report: [UInt8]
        var afterMS: Int
    }

    /// The steps of a write, all or nothing: a malformed or unbounded step refuses the whole write.
    static func steps(_ raw: [[String: Any]]) -> Result<[Step], Failure> {
        guard raw.count <= maxSteps else { return .failure(.badRequest("write has more than \(maxSteps) steps")) }
        var steps: [Step] = []
        steps.reserveCapacity(raw.count)
        for fields in raw {
            guard let hex = fields["report"] as? String, let bytes = RemoteWire.unhex(hex),
                  !bytes.isEmpty, bytes.count <= maxReportBytes else {
                return .failure(.badRequest("write has a report this worker cannot read"))
            }
            let after = (fields["after_ms"] as? NSNumber)?.intValue ?? 0
            guard (0...maxStepMilliseconds).contains(after) else {
                return .failure(.badRequest("write waits longer than \(maxStepMilliseconds) ms after a report"))
            }
            steps.append(Step(report: [UInt8](bytes), afterMS: after))
        }
        guard steps.reduce(0, { $0 + $1.afterMS }) <= maxTotalMilliseconds else {
            return .failure(.badRequest("write takes longer than \(maxTotalMilliseconds) ms"))
        }
        return .success(steps)
    }

    /// `AA:BB:CC:DD:EE:FF`.
    static func isAddress(_ text: String) -> Bool {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 6 && parts.allSatisfy { $0.count == 2 && UInt8($0, radix: 16) != nil }
    }

    // MARK: -

    private func start(_ record: Data) async -> Result<[String: Any], Failure> {
        if lock.withLock({ started }) { return .success(["started": true]) }
        do {
            try await link.start(record: record)
            lock.withLock { started = true }
            return .success(["started": true])
        } catch ClassicHIDDevice.Failure.unauthorized {
            return .failure(.permission("Bluetooth"))
        } catch ClassicHIDDevice.Failure.unavailable {
            return .failure(.unavailable)
        } catch {
            logger.error("HID record not published: \(String(describing: error), privacy: .public)")
            return .failure(.failed("bluetoothd refused the HID record"))
        }
    }

    /// Opens `address`'s HID channels; true once open. While a phone asked for can't be reached (never paired: the
    /// setup's Pair step), this Mac stays discoverable, so it shows under the iPhone's Bluetooth devices to tap (it never
    /// did: `setDiscoverable` had no caller, 2026-12-15); once every phone asked for is linked it stops.
    private func connect(_ address: String) async -> Bool {
        let linked = await reach(address)
        let discoverable = lock.withLock {
            if linked { waiting.remove(ClassicHIDDevice.key(address)) } else { waiting.insert(ClassicHIDDevice.key(address)) }
            return !waiting.isEmpty
        }
        link.setDiscoverable(discoverable)
        return linked
    }

    private func reach(_ address: String) async -> Bool {
        if link.isConnected(address) { return true }
        link.connect(address: address)
        // wakeup-allow: a bounded wait (4 s) while one request is in flight: the phone accepts the HID channels about
        // a second after the connect; the link's state is read again every 100 ms and the wait ends either way.
        for _ in 0..<40 {
            // wakeup-allow: see above; bounded to 40 reads.
            try? await Task.sleep(for: .milliseconds(100))
            if link.isConnected(address) { return true }
        }
        return false
    }

    private func write(_ steps: [Step], to address: String?) async -> Result<[String: Any], Failure> {
        for step in steps {
            do {
                try link.write(step.report, to: address)
            } catch ClassicHIDDevice.Failure.notConnected {
                return .failure(.notConnected)
            } catch {
                return .failure(.failed("a report did not reach the iPhone: \(error)"))
            }
            // wakeup-allow: the gap between two reports of one gesture (a press held, a swipe's path); it runs only
            // while an input is being sent and is the gesture's timing, not a wait for an event.
            if step.afterMS > 0 { try? await Task.sleep(for: .milliseconds(step.afterMS)) }
        }
        return .success(["written": steps.count])
    }

    private func screenshot(udid: String, name: String, to file: URL) async -> Result<[String: Any], Failure> {
        do {
            try await capture.start(udid: udid, deviceName: name)
            try await capture.screenshot(udid: udid, to: file, wait: 3)
            return .success(["path": file.path])
        } catch {
            logger.info("capture device gave no frame: \(String(describing: error), privacy: .public)")
            return .failure(.noFrame)
        }
    }
}

extension WorkerServices {
    /// Answers one `iphone-bluetooth` line off the control thread (a long press or a capture never holds it).
    func answerBluetooth(id: Int?, request: Data) {
        let bluetooth = iphoneBluetooth
        // task-owner: one request; it ends with its answer, written to the control channel.
        Task.detached(priority: .userInitiated) { [channel] in
            let fields = (try? JSONSerialization.jsonObject(with: request)) as? [String: Any] ?? [:]
            let reply: Data
            switch await bluetooth.handle(fields) {
            case .success(let result): reply = RemoteWire.answer(id: id, result: result)
            case .failure(let failure): reply = RemoteWire.failure(id: id, code: failure.code, message: failure.description)
            }
            if id != nil { channel.write(reply) }
        }
    }
}
