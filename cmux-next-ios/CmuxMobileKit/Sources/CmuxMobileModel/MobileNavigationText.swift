import Foundation

/// Tab labels and the matching navigation titles live in a single package resource bundle.
package enum MobileNavigationText {
    package static let workspaces = String(localized: "mobile.navigation.workspaces", defaultValue: "Workspaces", bundle: .module)
    package static let workspacesTab = String(localized: "mobile.navigation.workspacesTab", defaultValue: "Workspaces", bundle: .module)
    package static let settings = String(localized: "mobile.navigation.settings", defaultValue: "Settings", bundle: .module)
    package static let teams = String(localized: "mobile.navigation.teams", defaultValue: "Teams", bundle: .module)
}
