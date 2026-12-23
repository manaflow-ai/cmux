import CmuxNextDaemon
import Foundation

extension CmuxRemoteService {
    /// A host call's JSON request as the worker's params, decoded off the main actor (iPhone Use's drivers).
    @concurrent nonisolated static func hostCallParams(_ request: Data) async throws -> CmuxNextDaemon.JSONValue {
        try JSONDecoder().decode(CmuxNextDaemon.JSONValue.self, from: request)
    }

    /// The worker's answer as the JSON bytes the driver reads, encoded off the main actor.
    @concurrent nonisolated static func hostCallAnswer(_ answer: CmuxNextDaemon.JSONValue) async throws -> Data {
        try JSONEncoder().encode(answer)
    }
}
