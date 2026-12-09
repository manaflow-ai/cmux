import AppKit
import CmuxNextCompat

/// The model picker's layout (``HomeChiefPickerController``). Four are built so they can be judged side by side in a
/// tagged dev build (the DEV bar's `1` to `4`, Control-Option-1 to 4); every other build opens the first.
enum HomeChiefPickerStyle: Int, CaseIterable, Identifiable, Sendable {
    /// An icon rail, the model list and a rail of reasoning and permissions, in one panel that grows out of the pill.
    case concentric = 1
    /// A menu: search, one flat list grouped by harness, and a tray along the bottom.
    case menu
    /// Two panes: the harnesses, account and permissions on the left; the models and effort on the right.
    case split
    /// Four levers; the model browser opens inside the same panel.
    case lens

    var id: Int { rawValue }

    private static let key = "cmuxNext.dev.chiefPickerStyle"

    /// The layout the pill opens: the DEV bar's pick in a dev build, the first layout elsewhere.
    @MainActor static var current: HomeChiefPickerStyle {
        get { HomeChiefOnboardingDev.isEnabled ? HomeChiefPickerStyle(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .concentric : .concentric }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// The appearance Meet Chief draws in: the chat's own, or a fixed light or dark stage (the DEV bar), so both looks
/// can be checked without changing the Mac's appearance.
enum HomeChiefOnboardingStage: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    var id: String { rawValue }
}

/// Whether this build shows Meet Chief's DEV bar: a Debug build or a tagged dev build, never a nightly or a release.
enum HomeChiefOnboardingDev {
    @MainActor static let isEnabled: Bool = {
        #if DEBUG
        return true
        #else
        return BuildIdentity(bundle: .main).kind == .dev
        #endif
    }()
}
