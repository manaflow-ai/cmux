import CmuxNextCompat
import Foundation

extension Bundle {
    /// This module's strings in the app's language (``AppLanguage``), so text switches live.
    /// Main-actor (this target's default), not `nonisolated`: SwiftPM's `Bundle.module` takes the
    /// target's default isolation on some toolchains, and every reader here is the grid view.
    static var localizedModule: Bundle { Bundle.module.inAppLanguage }
}
