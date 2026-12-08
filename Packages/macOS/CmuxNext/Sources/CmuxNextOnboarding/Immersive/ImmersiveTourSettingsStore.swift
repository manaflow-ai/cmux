public import CmuxNextSettings
public import Foundation

/// The person's own settings the Live Tour clears for its demo (`ImmersiveDemoContent.tourDemoResetPaths`:
/// background, opacity, material, density, layout...), kept on disk from just before the clear until
/// they are written back. An app that quits, crashes or relaunches for an update mid-walk puts them
/// back on its next launch, and a walk shown again keeps the first snapshot instead of reading the
/// cleared values as the person's. (Leo, 2026-12-07, after an update relaunched his NIGHTLY mid-walk: the
/// onboarding had overwritten his previous background settings and window sizing.)
///
/// A snapshot is written back only while it is fresh (`maxAge`), in this store's `format`, and within
/// `maxAttempts` tries: one older than that would put back settings the person has changed since, so it is
/// dropped instead, and so is one that keeps failing.
@MainActor
public struct ImmersiveTourSettingsStore {
    public static let key = "onboarding.immersive.tourSettingsSnapshot"
    static let savedAtKey = key + ".savedAt"
    static let formatKey = key + ".format"
    static let attemptsKey = key + ".attempts"
    static let format = 1
    /// A walk cut short by a quit, crash or update relaunch comes back within minutes; two days is generous.
    public static let maxAge: TimeInterval = 2 * 24 * 60 * 60
    public static let maxAttempts = 3

    let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The snapshot not yet written back; nil when there is none, it cannot be read, or it is stale (past
    /// `maxAge`, another format, or none of either recorded): a stale one is dropped.
    public func pending(now: Date = Date()) -> SettingsFileValues? {
        guard let data = defaults.data(forKey: Self.key) else { return nil }
        let savedAt = defaults.object(forKey: Self.savedAtKey) as? Double
        guard defaults.integer(forKey: Self.formatKey) == Self.format, let savedAt,
              now.timeIntervalSince1970 - savedAt <= Self.maxAge,
              let snapshot = try? SettingsFileValues(stored: data) else {
            clear()
            return nil
        }
        return snapshot
    }

    /// Keeps `snapshot` until ``clear()``. A snapshot already waiting is kept: it is the older one,
    /// read before any walk cleared the settings. Returns whether it was stored.
    @discardableResult
    public func keep(_ snapshot: SettingsFileValues, now: Date = Date()) -> Bool {
        guard pending(now: now) == nil, let data = try? snapshot.stored() else { return false }
        defaults.set(data, forKey: Self.key)
        defaults.set(now.timeIntervalSince1970, forKey: Self.savedAtKey)
        defaults.set(Self.format, forKey: Self.formatKey)
        defaults.removeObject(forKey: Self.attemptsKey)
        return true
    }

    public func clear() {
        for key in [Self.key, Self.savedAtKey, Self.formatKey, Self.attemptsKey] { defaults.removeObject(forKey: key) }
    }

    /// Writes a waiting snapshot back through `settings` and forgets it once that landed. A failed write keeps
    /// it for the next launch, up to `maxAttempts` tries, then drops it. Returns whether one was put back.
    @discardableResult
    public func restorePending(into settings: SettingsController?, now: Date = Date()) async -> Bool {
        guard let settings, let snapshot = pending(now: now) else { return false }
        do {
            try await settings.restore(snapshot)
        } catch {
            let attempts = defaults.integer(forKey: Self.attemptsKey) + 1
            if attempts >= Self.maxAttempts { clear() } else { defaults.set(attempts, forKey: Self.attemptsKey) }
            return false
        }
        clear()
        return true
    }
}
