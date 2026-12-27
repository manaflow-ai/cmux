public import CmuxNextSettings
public import Foundation

/// The person's own settings the Live Tour clears for its demo (`ImmersiveDemoContent.tourDemoResetPaths`:
/// background, opacity, material, density, layout...), kept on disk from just before the clear until
/// they are written back. An app that quits, crashes or relaunches for an update mid-walk puts them
/// back on its next launch, and a walk shown again keeps the first snapshot instead of reading the
/// cleared values as the person's. (Leo, 2026-12-07, after an update relaunched his NIGHTLY mid-walk: the
/// onboarding had overwritten his previous background settings and window sizing.)
@MainActor
public struct ImmersiveTourSettingsStore {
    public static let key = "onboarding.immersive.tourSettingsSnapshot"

    let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The snapshot not yet written back; nil when there is none (or it cannot be read).
    ///
    /// SECURITY: any process of this user can write the stored one, so only what the tour itself clears comes from it.
    public func pending() -> SettingsFileValues? {
        guard let data = defaults.data(forKey: Self.key) else { return nil }
        return try? SettingsFileValues(stored: data).restricted(to: SettingsController.pathsWritten(by: ImmersiveDemoContent.tourDemoResetPaths))
    }

    /// Keeps `snapshot` until ``clear()``. A snapshot already waiting is kept: it is the older one,
    /// read before any walk cleared the settings. Returns whether it was stored.
    @discardableResult
    public func keep(_ snapshot: SettingsFileValues) -> Bool {
        guard pending() == nil, let data = try? snapshot.stored() else { return false }
        defaults.set(data, forKey: Self.key)
        return true
    }

    public func clear() {
        defaults.removeObject(forKey: Self.key)
    }

    /// Writes a waiting snapshot back through `settings` and forgets it once that landed; a failed
    /// write keeps it for the next try. Returns whether one was put back.
    @discardableResult
    public func restorePending(into settings: SettingsController?) async -> Bool {
        guard let settings, let snapshot = pending() else { return false }
        do {
            try await settings.restore(snapshot)
        } catch {
            return false
        }
        clear()
        return true
    }
}
