import AppKit

/// The four model picker designs Meet Chief's pill can open (the DEV bar's 1 to 4, Control-Option-1 to 4). Each
/// sets the same four things (harness, model, reasoning, permissions) and shows the same account line; they differ
/// in structure only.
enum ChiefPickerVariant: Int, CaseIterable, Identifiable {
    /// A 46 pt icon rail, searchable models in the middle, reasoning and permissions on the right, every column's
    /// header on one hairline: the agent pane's `ModelPicker.tsx` in native glass.
    case lens = 1
    /// One search bar, harness pills under it, models left and reasoning with permissions right, a receipt bar.
    case spotlight = 2
    /// A narrow module: a segmented harness bar, a short model list, two inline rows for reasoning and permissions.
    case controlCenter = 3
    /// A wide, low drawer: harness and account cards, models, then reasoning and permissions side by side.
    case inspector = 4

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .lens: "1 · 3-Column Glass Lens"
        case .spotlight: "2 · Spotlight Command Lens"
        case .controlCenter: "3 · Control Center Module"
        case .inspector: "4 · Inspector Glass Drawer"
        }
    }

    /// The card's size at the default text size; fixed while it shows, so nothing jumps as a filter narrows the list.
    /// Each includes the ``moreHeight`` strip at the bottom.
    var size: CGSize {
        switch self {
        case .lens: CGSize(width: 540, height: 404 + Self.moreHeight)
        case .spotlight: CGSize(width: 580, height: 468 + Self.moreHeight)
        case .controlCenter: CGSize(width: 360, height: 584 + Self.moreHeight)
        case .inspector: CGSize(width: 640, height: 360 + Self.moreHeight)
        }
    }

    /// The bottom strip with More Settings… (Settings > Chief), under every design.
    static let moreHeight: CGFloat = 32

    /// The card's outer radius; every row and well inside derives its own from it (outer minus inset).
    var cornerRadius: CGFloat {
        switch self {
        case .lens: 16
        case .spotlight: 20
        case .controlCenter: 24
        case .inspector: 14
        }
    }

    private static let defaultsKey = "cmux.dev.chiefPickerVariant"

    /// The variant the pill opens: the last one picked in the DEV bar, else the lens.
    /// The design in use: the one the DEV bar or Control-Option-1 to 4 picked in a dev build; Lens in a release.
    static var stored: ChiefPickerVariant {
        get {
            guard HomeChiefOnboardingDevBar.isAvailable else { return .lens }
            return ChiefPickerVariant(rawValue: UserDefaults.standard.integer(forKey: defaultsKey)) ?? .lens
        }
        set {
            guard HomeChiefOnboardingDevBar.isAvailable else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }
}
