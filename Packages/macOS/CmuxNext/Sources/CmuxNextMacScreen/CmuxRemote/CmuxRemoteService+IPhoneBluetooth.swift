import CmuxNextDaemon
public import Foundation

extension CmuxRemoteService {
    /// One request of iPhone Use's `bluetooth` driver to cmux Remote's Computer Use worker, which is the Mac's
    /// Bluetooth keyboard and pointer and reads the phone's capture device under the grants it holds
    /// (`remote-host-call computer_use.iphone_bluetooth`, the verified app only; CmuxRemote IPhoneBluetooth.swift).
    /// `request` and the answer are JSON objects; the app hands this to CmuxNextPhone's `BluetoothHostCall`.
    public func iphoneBluetooth(_ request: Data) async throws -> Data {
        let params = try JSONDecoder().decode(CmuxNextDaemon.JSONValue.self, from: request)
        // A gesture's reports and a first capture take seconds; the worker bounds a write to 15 s.
        return try JSONEncoder().encode(try await call("computer_use.iphone_bluetooth", params, timeout: .seconds(25)))
    }
}
