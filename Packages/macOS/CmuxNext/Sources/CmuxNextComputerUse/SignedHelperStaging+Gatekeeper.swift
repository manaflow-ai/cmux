import CmuxNextCompat
import CmuxNextWakeups
import Foundation

nonisolated extension SignedHelperStaging {
    /// `/usr/bin/gktool scan`: warms macOS Gatekeeper silently on a freshly copied helper bundle so
    /// first spawn does not show CoreServicesUIAgent's focus-stealing "Verifying..." dialog.
    @concurrent static func prewarmGatekeeper(_ bundle: URL) async {
        let gktool = URL(fileURLWithPath: "/usr/bin/gktool")
        guard FileManager.checked.isExecutableFile(atPath: gktool.path) else { return }
        let request = ProcessRequest(gktool, ["scan", bundle.path],
                                     environment: ["PATH": "/usr/bin:/bin"], timeout: .seconds(30))
        _ = try? await AsyncProcess().run(request)
    }
    /// `/usr/bin/ditto --noqtn`: a bundle copy that keeps the signature and drops quarantine.
    @concurrent static func ditto(_ source: URL, _ destination: URL) async -> Bool {
        let request = ProcessRequest(URL(fileURLWithPath: "/usr/bin/ditto"), ["--noqtn", source.path, destination.path],
                                     environment: ["PATH": "/usr/bin:/bin"], timeout: .seconds(60))
        guard let outcome = try? await AsyncProcess().run(request) else { return false }
        return outcome.succeeded
    }

}
