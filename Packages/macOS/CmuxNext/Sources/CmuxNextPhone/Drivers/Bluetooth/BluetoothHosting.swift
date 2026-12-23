public import Foundation

/// How the bluetooth driver reaches the process that is the Mac's Bluetooth keyboard and pointer and reads the
/// phone's capture device: the Computer Use helper, which holds the system grants (Bluetooth, Camera beside Screen
/// Recording and Accessibility), each allowed once by the person (plans/cmux-next/iphone-use.md). The app's host is
/// ``BluetoothHostCall`` over `CmuxRemoteService.iphoneBluetooth` (`remote-host-call computer_use.iphone_bluetooth`).
/// One JSON object in, one out; the same shape as ``MirroringHosting``.
public protocol BluetoothHosting: Sendable {
    /// Sends `request` (`{"op": ...}`) and returns the helper's answer fields. Throws ``BluetoothHostError``.
    func call(_ request: Data) async throws -> Data
}

/// A ``BluetoothHosting`` over one call: the app passes cmux Remote's `iphoneBluetooth(_:)`. A refusal's text
/// becomes a ``BluetoothHostError`` (``BluetoothHostError/parse(_:)``).
public struct BluetoothHostCall: BluetoothHosting {
    let send: @Sendable (Data) async throws -> Data
    public init(_ send: @escaping @Sendable (Data) async throws -> Data) { self.send = send }

    public func call(_ request: Data) async throws -> Data {
        do { return try await send(request) } catch let error as BluetoothHostError { throw error } catch {
            throw BluetoothHostError.parse(String(describing: error))
        }
    }
}

/// What the helper refused, by its code (`bluetooth_unavailable`, `permission`, `bluetooth_not_connected`, ...).
public struct BluetoothHostError: Error, Sendable, Hashable, CustomStringConvertible {
    public var code: String
    public var message: String
    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "\(code): \(message)" }
    /// The helper is not running (Computer Use off, no cmux Remote).
    public static let unavailable = "remote_host_unavailable"
    /// The helper that runs is from an older cmux and has no Bluetooth driver (the daemon refuses at once,
    /// computer_use_host/iphone.rs): a DEV build without its own helper runs the installed cmux NIGHTLY's.
    public static let outdated = "helper_outdated"

    /// A refusal as the daemon passes it on ("<code>: <message>", sometimes inside a longer text); a text with no
    /// code reads as ``unavailable``.
    public static func parse(_ text: String) -> BluetoothHostError {
        let text = HostRefusalText.body(text)
        let codes = [outdated, "bluetooth_unavailable", "bluetooth_off", "bluetooth_not_connected", "capture_no_frame", "capture_no_device",
                     "capture_ambiguous", "capture_mismatch", "capture_unavailable", "permission", "bad_request",
                     "failed", "worker_unavailable", "unknown_method", "origin.forbidden"]
        for code in codes {
            if let range = text.range(of: code + ": ") {
                return BluetoothHostError(code: code, message: String(text[range.upperBound...]))
            }
        }
        return BluetoothHostError(code: unavailable, message: text)
    }
}
