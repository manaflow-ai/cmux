#if os(iOS)
import CmuxMobileAuth
import CmuxMobileModel
import SwiftUI

/// What a feature's Settings rows read: the objects ``SettingsScreen`` holds.
struct SettingsRowContext {
    let auth: CmuxMobileAuthModel
    let store: AppStore
    let settings: SettingsStore
}

/// One feature's rows in a Settings section, declared in the feature's own
/// `SettingsFeatureRows+<Name>.swift` and listed once in `SettingsFeatureRowCatalog.swift`, so a lane
/// adding a row edits no shared section. A feature with a page of its own gives it as `destination`;
/// its rows push it with `NavigationLink(value: SettingsRoute.feature(id))`.
struct SettingsFeatureRows: Identifiable, Sendable {
    /// The section the rows sit in, after that section's own rows.
    enum Placement: Sendable {
        /// A section of their own, right under the account.
        case top
        /// The untitled section with Chief Calls, Terminal, Browser and Composer: after Compact workspace list.
        case general
        /// Developer (DEBUG and Demo builds only): after "Demo at next launch".
        case developer
    }

    /// Stable name; also the ``SettingsRoute/feature(_:)`` value and the `-cmux-mobile-settings-page` name of its page.
    let id: String
    let placement: Placement
    let rows: @MainActor @Sendable (SettingsRowContext) -> AnyView
    var destination: (@MainActor @Sendable (SettingsRowContext) -> AnyView)?

    init(id: String, placement: Placement,
         rows: @escaping @MainActor @Sendable (SettingsRowContext) -> AnyView,
         destination: (@MainActor @Sendable (SettingsRowContext) -> AnyView)? = nil) {
        self.id = id
        self.placement = placement
        self.rows = rows
        self.destination = destination
    }

    /// The feature whose page `id` names, if it has one.
    static func page(_ id: String) -> SettingsFeatureRows? {
        catalog.first { $0.id == id && $0.destination != nil }
    }
}

/// Every registered feature's rows for one section, in catalog order.
struct SettingsFeatureRowList: View {
    let placement: SettingsFeatureRows.Placement
    let context: SettingsRowContext

    var body: some View {
        ForEach(SettingsFeatureRows.catalog.filter { $0.placement == placement }) { feature in
            feature.rows(context)
        }
    }
}
#endif
