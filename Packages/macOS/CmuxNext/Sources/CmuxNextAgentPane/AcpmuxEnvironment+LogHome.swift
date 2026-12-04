public import CmuxNextCompat
public import Foundation

nonisolated extension AcpmuxEnvironment {
    /// The home ``resolve(build:bundledBinDirectory:environment:userHome:uid:isExecutable:launchEnvironment:)``
    /// gives, without its team check on the executable: only for reading the daemon's logs (its
    /// `panics.jsonl`), never to start or reach a daemon.
    ///
    /// The home follows the build and `ACPMUX_HOME`, never which executable was found, so the
    /// check changes nothing here. It costs this app's own code signature
    /// (``AcpmuxServerPeer/ownTeam``) and a strict check of the acpmux binary, which crash
    /// reporting's launch setup paid on the main thread: 250 ms to 2 s at launch (Sentry, NEXT
    /// nightly, issue 74458). The first caller that does launch or connect pays it instead, off main.
    public static func homeSkippingTrustCheck(
        build: BuildIdentity?,
        bundledBinDirectory: URL?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        uid: UInt32 = getuid(),
        isExecutable: ((String) -> Bool)? = nil
    ) -> URL? {
        // nil: resolve's own executable check.
        guard let isExecutable else {
            return resolve(build: build, bundledBinDirectory: bundledBinDirectory, environment: environment, userHome: userHome,
                           uid: uid, executableOverride: nil, teamIdentifier: nil, isTrustedExecutable: { _, _ in true })?.home
        }
        return resolve(build: build, bundledBinDirectory: bundledBinDirectory, environment: environment, userHome: userHome,
                uid: uid, isExecutable: isExecutable, executableOverride: nil,
                teamIdentifier: nil, isTrustedExecutable: { _, _ in true })?.home
    }
}
