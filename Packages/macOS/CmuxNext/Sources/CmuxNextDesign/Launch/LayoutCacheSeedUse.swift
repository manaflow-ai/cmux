import CCmuxLayoutCacheFFI

/// `SeedUse` (seed.rs): `use` is `draw` or `refuse`, with `why` (`SeedRefusal`, snake_case) when refused.
public nonisolated struct LayoutCacheSeedUse: Codable, Sendable, Equatable {
    public var use: String
    public var why: String?
    public var draws: Bool { use == "draw" }
}

nonisolated extension LayoutCacheFFI {
    /// Whether a chat's render seed draws at this launch (seed.rs `seed_use`): `headerJSON` is the seed's
    /// header as the page wrote it (snake_case). nil when the ABI answered nothing (a malformed header):
    /// the caller then serves no seed, as for a refusal.
    public static func seedUse(headerJSON: String, sessionId: String, protocolVersion: UInt32) -> LayoutCacheSeedUse? {
        decode(LayoutCacheSeedUse.self, cmux_layout_cache_seed_use(headerJSON, sessionId, protocolVersion))
    }
}
