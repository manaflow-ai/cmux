#if os(iOS)
import Observation
import UIKit

/// The Home Screen icons Settings > Appearance > App Icon offers. Automatic is the primary icon
/// (`AppIcon.icon`): iOS draws its light, dark, tinted or clear look, whichever the person picked for
/// the Home Screen. The others are alternate icons, named as the project compiles them
/// (`project.yml`'s `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES`; `export-app-icon.sh check` and
/// `tests/test_app_icon_wiring.py` keep the lists equal):
/// - Light, Dark: the same icon with one look in every appearance, so a dark Home Screen keeps the
///   light icon and the other way round.
/// - Mono: the white chevron on black (`design/AppIcon-Mono.icon`).
/// - Tinted, Tinted Dark, Clear, Clear Dark: the icon's own tinted and clear looks, as iOS draws them,
///   kept on any Home Screen.
/// All of them are in `cmux-next-ios/AppIcons` (`export-app-icon.sh pinned`).
/// A tinted or clear Home Screen restyles every icon, alternate ones too: that part is the system's.
enum AppIconChoice: String, CaseIterable, Identifiable, Sendable {
    case automatic = "AppIcon"
    case light = "AppIcon-Light"
    case dark = "AppIcon-Dark"
    case mono = "AppIcon-Mono"
    case tinted = "AppIcon-Tinted"
    case tintedDark = "AppIcon-TintedDark"
    case clear = "AppIcon-Clear"
    case clearDark = "AppIcon-ClearDark"

    var id: String { rawValue }

    /// The name `setAlternateIconName` takes: nil for the primary icon.
    var alternateIconName: String? { self == .automatic ? nil : rawValue }

    /// The choice an `alternateIconName` names. Nil is the primary icon, and so is a name this build no
    /// longer ships (iOS keeps showing the primary for it).
    init(alternateIconName: String?) {
        self = alternateIconName.flatMap(Self.init(rawValue:)) ?? .automatic
    }

    var title: String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        case .mono: String(localized: "Mono")
        case .tinted: String(localized: "Tinted")
        case .tintedDark: String(localized: "Tinted Dark")
        case .clear: String(localized: "Clear")
        case .clearDark: String(localized: "Clear Dark")
        }
    }

    /// The preview image set in this module's `AppIconPreviews.xcassets` (`export-app-icon.sh previews`):
    /// the icon at 60 pt, its light look with its dark look as the dark appearance.
    var previewName: String { "AppIconPreview-\(rawValue)" }
    /// The bundle the previews are in.
    static var previewBundle: Bundle { .module }
}

/// What ``AppIconStore`` needs from `UIApplication`, so tests can stand in for it.
@MainActor protocol AlternateIconHost: AnyObject {
    var supportsAlternateIcons: Bool { get }
    var alternateIconName: String? { get }
    func setAlternateIconName(_ name: String?) async throws
}

extension UIApplication: AlternateIconHost {}

/// The Home Screen icon the person picked. iOS itself keeps the choice across launches and updates
/// (`alternateIconName`); this only mirrors it for the page and applies a new one.
@MainActor @Observable final class AppIconStore {
    static let shared = AppIconStore(host: UIApplication.shared)

    /// The icon the page shows as chosen: the one just tapped while iOS applies it, else iOS's.
    private(set) var choice: AppIconChoice
    /// Why the last change failed, until the next one.
    private(set) var failure: String?

    @ObservationIgnored private let host: any AlternateIconHost
    /// Counts changes, so a slow earlier one never overwrites a later one's result.
    @ObservationIgnored private var generation = 0

    init(host: any AlternateIconHost) {
        self.host = host
        choice = AppIconChoice(alternateIconName: host.alternateIconName)
    }

    /// Whether this device can switch icons at all (every iPhone and iPad can; kept for the system's say).
    var isSupported: Bool { host.supportsAlternateIcons }

    /// Re-read iOS's choice (the page opening): it is the truth, whatever the page last showed.
    func refresh() {
        choice = AppIconChoice(alternateIconName: host.alternateIconName)
    }

    /// Apply `next`. The page shows it at once; iOS confirms with its own "You have changed the icon"
    /// alert. On failure the page goes back to the icon iOS still has and says why.
    func choose(_ next: AppIconChoice) async {
        let current = AppIconChoice(alternateIconName: host.alternateIconName)
        failure = nil
        choice = next
        guard next != current else { return }
        generation += 1
        let mine = generation
        do {
            try await host.setAlternateIconName(next.alternateIconName)
        } catch {
            guard mine == generation else { return }
            choice = AppIconChoice(alternateIconName: host.alternateIconName)
            failure = String(localized: "Couldn't change the app icon: \(error.localizedDescription)")
        }
    }
}
#endif
