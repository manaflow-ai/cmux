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
    }}
