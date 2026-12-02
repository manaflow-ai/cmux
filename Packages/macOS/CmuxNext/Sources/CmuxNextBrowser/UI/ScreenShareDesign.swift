import Foundation

/// The two looks each of the screen-share picker and the helper's grant notice have while the person picks one
/// (https://github.com/manaflow-ai/cmux/issues/13742). A DEBUG build reads `CMUX_NEXT_DEBUG_SCREEN_SHARE_PICKER`
/// (`menu`, `list`) and `CMUX_NEXT_DEBUG_SCREEN_SHARE_GRANT` (`settings`, `ask`); a release build has the defaults.
nonisolated struct ScreenShareDesign: Hashable, Sendable {
    nonisolated enum Picker: String, Hashable, Sendable {
        /// One pop-up menu of the displays and windows in the bar.
        case menu
        /// The displays and windows as rows in the bar, one selected.
        case list
    }

    nonisolated enum Grant: String, Hashable, Sendable {
        /// The page's share asks macOS for the helper at once, and the bar says where to turn it on.
        case settings
        /// The bar asks first (Continue); then macOS asks, and the bar lists the steps.
        case ask
    }

    var picker: Picker
    var grant: Grant

    init(picker: Picker = .menu, grant: Grant = .settings) {
        self.picker = picker
        self.grant = grant
    }

    /// This run's looks.
    static let current: ScreenShareDesign = {
        var design = ScreenShareDesign()
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if let picker = environment["CMUX_NEXT_DEBUG_SCREEN_SHARE_PICKER"].flatMap(Picker.init(rawValue:)) { design.picker = picker }
        if let grant = environment["CMUX_NEXT_DEBUG_SCREEN_SHARE_GRANT"].flatMap(Grant.init(rawValue:)) { design.grant = grant }
        #endif
        return design
    }()
}
