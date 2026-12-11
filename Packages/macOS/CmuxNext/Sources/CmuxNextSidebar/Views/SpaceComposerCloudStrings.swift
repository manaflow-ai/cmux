import Foundation

// The Create a Space page's cmux Cloud copy (`SpaceComposerComputerMenu+Cloud`).
extension Strings {
    static var spaceComposerCloud: String { String(localized: "sidebar.spaceComposer.computer.cloud", defaultValue: "cmux Cloud", bundle: .localizedModule) }
    static var spaceComposerCloudSignIn: String {
        String(localized: "sidebar.spaceComposer.computer.cloud.signIn", defaultValue: "Sign In to Use cmux Cloud…", bundle: .localizedModule)
    }
    static var spaceComposerCloudLoading: String {
        String(localized: "sidebar.spaceComposer.computer.cloud.loading", defaultValue: "Loading Environments…", bundle: .localizedModule)
    }
    static var spaceComposerCloudNoEnvironments: String {
        String(localized: "sidebar.spaceComposer.computer.cloud.none", defaultValue: "No Environments: Add One in Settings > Accounts", bundle: .localizedModule)
    }
    /// The Computer row's value for a Cloud Space: "cmux Cloud · web-app".
    static func spaceComposerCloudValue(_ environment: String) -> String {
        String(format: String(localized: "sidebar.spaceComposer.computer.cloud.value", defaultValue: "cmux Cloud · %@", bundle: .localizedModule), environment)
    }
}
