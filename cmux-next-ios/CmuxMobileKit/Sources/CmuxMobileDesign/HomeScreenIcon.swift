#if os(iOS)
import UIKit

/// The icon the person sees on their home screen: the alternate icon they picked
/// (`UIApplication.alternateIconName`), else the primary one. Read from the PNG actool writes
/// beside the binary for `CFBundleIconFiles`, never `UIImage(named: "AppIcon")`: the Icon
/// Composer icon's catalog entry fails an assertion inside UIKit and aborts the app (seen in the
/// live run, 2026-10-23). Nil outside an app bundle (package tests, previews).
public enum HomeScreenIcon {
    @MainActor public static func current() -> UIImage? {
        let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any]
        if let name = UIApplication.shared.alternateIconName,
           let alternates = icons?["CFBundleAlternateIcons"] as? [String: Any],
           let image = image(in: alternates[name] as? [String: Any]) {
            return image
        }
        return image(in: icons?["CFBundlePrimaryIcon"] as? [String: Any])
    }

    /// The largest PNG one icon entry names: its last `CFBundleIconFiles` base at @3x, @2x, then @1x.
    private static func image(in entry: [String: Any]?) -> UIImage? {
        for base in ((entry?["CFBundleIconFiles"] as? [String]) ?? []).reversed() {
            for suffix in ["@3x", "@2x", ""] {
                if let path = Bundle.main.path(forResource: base + suffix, ofType: "png"),
                   let image = UIImage(contentsOfFile: path) {
                    return image
                }
            }
        }
        return nil
    }
}
#endif
