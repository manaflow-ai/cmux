#if os(iOS)
// How to add Settings rows: declare `extension SettingsFeatureRows { static let myFeature = ... }` in its
// own `SettingsFeatureRows+<Name>.swift` beside this file, then add one `.myFeature,` line at the end of
// the list below. This file merges with the repo's insertions driver (.gitattributes, cmux-insertions-v1):
// two lanes that each append a line both keep theirs instead of conflicting.
// tests/test_ios_registry_files.py checks every declaration is listed exactly once.
extension SettingsFeatureRows {
    /// Registered feature rows, in the order they draw within their section.
    static let catalog: [SettingsFeatureRows] = [
        .horizontalTabs,
        .devSwitches,
        .performance,
        .permissionsOnboarding,
        .sessionTimeline,
        .diagnosticsOnboarding,
    ]
}
#endif
