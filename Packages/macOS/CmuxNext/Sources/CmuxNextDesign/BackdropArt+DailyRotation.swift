import CmuxNextDesignTokens

/// The works Shuffle Daily turns through, in catalog order: `wallpaper.dailyRotation` in cmux-design-core
/// (`ROTATION`). DailyBackgroundTests keeps it equal to the catalog, so a newly added work is listed there too.
extension BackdropArt {
    public nonisolated static let dailyRotation: [BackdropArt] =
        DesignCore.value("wallpaper.dailyRotation", as: [String].self, else: allCases.map(\.rawValue))
            .compactMap(BackdropArt.init(rawValue:))
}
