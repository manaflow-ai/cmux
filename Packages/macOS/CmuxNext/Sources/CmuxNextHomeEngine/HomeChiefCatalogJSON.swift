public import CmuxNextDaemon
import Foundation
import CmuxNextCompat

/// The harness model catalog as the daemon's `JSONValue`, for Chief onboarding: one encode and decode of the
/// catalog, run on the concurrent pool, not on the main actor that asked for it.
public nonisolated struct HomeChiefCatalogJSON {
    public nonisolated init() {}
    @concurrent public static func daemonValue<Value: Encodable & Sendable>(_ value: Value) async -> CmuxNextDaemon.JSONValue? {
        guard let data = try? JSONCoders.encode(value) else { return nil }
        return try? JSONCoders.decode(CmuxNextDaemon.JSONValue.self, from: data)
    }
}
