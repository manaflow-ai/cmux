import CmuxNextDaemon
public import Foundation

extension CmuxRemoteService {
    /// One request of iPhone Use's `mirroring` driver to cmux Remote's Computer Use worker, which captures
    /// and drives the iPhone Mirroring window under the grants it already holds
    /// (`remote-host-call computer_use.iphone_mirroring`, the verified app only; CmuxRemote IPhoneMirroring.swift).
    /// `request` and the answer are JSON objects; the app hands this to CmuxNextPhone's `MirroringHostCall`.
    public func iphoneMirroring(_ request: Data) async throws -> Data {
        let params = try JSONDecoder().decode(CmuxNextDaemon.JSONValue.self, from: request)
        return try JSONEncoder().encode(try await call("computer_use.iphone_mirroring", params, timeout: .seconds(25)))
    }
}
