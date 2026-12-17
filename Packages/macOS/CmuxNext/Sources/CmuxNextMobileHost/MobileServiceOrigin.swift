import Foundation

/// The mobile service phones and this Mac meet at. Its own type, not an ``IPhoneHostService`` extension, so that
/// type does not grow.
nonisolated enum MobileServiceOrigin {
    /// Production sign-in's mobile service.
    static let production = URL(string: "https://mobile-api.cmux.dev")
    /// Development sign-in's mobile service (the dev Worker).
    static let development = URL(string: "https://cmux-mobile-api-dev.debussy.workers.dev")

    /// The mobile service this launch meets: a Debug launch's `CMUX_NEXT_MOBILE_API_URL` first (a launch variable;
    /// CMUX_NEXT_* survive the launch), then the selected backend's, then production's or development's by the
    /// sign-in. The override goes first because every launch has a runtime selection, so an override behind it
    /// never took effect.
    static func resolve(override: URL?, selected: URL?, production: Bool) -> URL? {
        override ?? selected ?? (production ? Self.production : Self.development)
    }
}
