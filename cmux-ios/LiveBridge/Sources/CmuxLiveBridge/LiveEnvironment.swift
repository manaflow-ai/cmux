import CmuxDomain
import CmuxMobileAuth
import CmuxMobileChief
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Observation

/// The app's live ports: the composition root builds one at launch and hands its ports to the
/// screens. It owns the old sign-in model and, while signed in, one live coordinator.
@MainActor
@Observable
public final class LiveEnvironment {
    public let session: any SessionService
    public let build: BuildInfo

    @ObservationIgnored private let auth: CmuxMobileAuthModel

    public init(environment: [String: String] = ProcessInfo.processInfo.environment, bundle: Bundle = .main) {
        #if DEBUG
        let devBuild = true
        #else
        let devBuild = false
        #endif
        let auth = CmuxMobileAuthModel.live(
            environment: environment,
            bundleIdentifier: bundle.bundleIdentifier,
            devTag: bundle.object(forInfoDictionaryKey: "CmuxMobileDevTag") as? String,
            devBuild: devBuild
        )
        self.auth = auth
        session = LiveSession(auth: auth)
        build = BuildInfo(bundle: bundle)
    }
}

extension BuildInfo {
    /// What the bundle's Info.plist says this build is.
    init(bundle: Bundle) {
        func text(_ key: String) -> String? {
            let value = (bundle.object(forInfoDictionaryKey: key) as? String)?.trimmingCharacters(in: .whitespaces)
            return value?.isEmpty == false ? value : nil
        }
        var tag = text("CmuxMobileTag")
        if tag?.hasPrefix(".") == true { tag?.removeFirst() }
        self.init(
            version: text("CFBundleShortVersionString") ?? "",
            build: text("CFBundleVersion") ?? "",
            tag: tag?.isEmpty == false ? tag : nil,
            commit: text("CmuxMobileSourceCommit")
        )
    }
}
