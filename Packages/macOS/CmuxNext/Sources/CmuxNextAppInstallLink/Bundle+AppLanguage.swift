import CmuxNextCompat
import Foundation

extension Bundle {
    /// This module's strings in the app's language (``AppLanguage``), so text switches live.
    nonisolated static var localizedModule: Bundle { Bundle.module.inAppLanguage }
}
