/// Settings store seam for diff display preferences (`SettingsDiffPrefs`), allowing `CmuxNextDiff`
/// to read and update `diff.*` settings without depending on `CmuxNextSettings`.
@MainActor
public protocol DiffSettingsAccess: AnyObject {
    /// The raw `diff` section object from the settings file root, if present.
    var diffSettingsSection: JSONValue? { get }
    /// Whether `path` is backed by a registered settings schema descriptor.
    func hasDiffSettingSchema(at path: [String]) -> Bool
    /// Writes `value` (or removes it when nil) at `path` on behalf of the diff page.
    func setDiffSetting(at path: [String], to value: JSONValue?) async throws
}
