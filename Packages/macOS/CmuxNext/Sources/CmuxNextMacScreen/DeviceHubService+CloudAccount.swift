public import CmuxNextCompat
import CmuxNextDesign
import CmuxNextDevices

extension DeviceHubService {
    /// The hub follows the selected account and keeps preview environments in their own storage namespace.
    public convenience init(pages: MacScreenPages, auth: any DeviceHubCloudAuth, configuration: any DeviceHubCloudConfiguration,
                            bundleIdentifier: String?, loginKeychain: LoginKeychain) {
        let account = Account(awaitRestored: { await auth.awaitRestored() },
                              userID: { auth.isSignedIn ? (auth.deviceHubUserID ?? "") : nil },
                              accessToken: { try await auth.deviceHubAccessToken() },
                              isRestoring: { auth.isRestoring })
        // The home page's and cards' Sign In say what they sign in to (Rust's backend label).
        pages.signInBackend = configuration.deviceHubBackendLabel.map { SignInButton.backendLine(kind: $0.kind, title: $0.title, detail: $0.detail) }
        let hubBundle = configuration.deviceHubStorageNamespace.map { "\(configuration.deviceHubBundleID ?? "cmux").cloud.\($0)" } ?? bundleIdentifier
        self.init(pages: pages, account: account, bundleIdentifier: hubBundle,
                  loginKeychain: loginKeychain, selectedBaseURL: configuration.deviceHubOrigin,
                  buildSpace: Self.hubBuildSpace(configuration))
    }

    /// The hub's build space: the build's cloud data space, so a tagged dev
    /// build's Mac is a device of its tag's space on the hub as it is everywhere else. A DEV build with no usable
    /// tag makes no hub calls rather than join NIGHTLY's devices.
    nonisolated static func hubBuildSpace(_ configuration: any DeviceHubCloudConfiguration) -> DeviceHubBuildSpace {
        switch configuration.deviceHubBuildSpace {
        case .unusable: .unusable
        case .nightly: .nightly
        case .dev(let value): .dev(value)
        }
    }
}
