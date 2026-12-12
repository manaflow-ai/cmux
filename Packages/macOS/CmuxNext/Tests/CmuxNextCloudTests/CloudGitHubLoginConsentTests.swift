@testable import CmuxNextCloud
import Foundation
import Testing

@Suite struct CloudGitHubLoginConsentTests {
    @Test func childEnvironmentIncludesHomebrewAndLocalBinOnPath() {
        let env = CloudMachineIO.childEnvironment([
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": "/Users/test",
        ])
        let parts = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        #expect(parts.contains("/opt/homebrew/bin"))
        #expect(parts.contains("/usr/local/bin"))
        #expect(parts.contains("/Users/test/.local/bin"))
        #expect(parts.prefix(4) == ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
    }
}
