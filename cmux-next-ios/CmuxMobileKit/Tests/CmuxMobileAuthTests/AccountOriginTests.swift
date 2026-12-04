#if os(iOS)
@testable import CmuxMobileAuth
import CmuxAuthRuntime
import Testing

/// Where Delete Account sends `DELETE /api/account`. A development-Stack build (DEBUG, Demo,
/// TestFlightStaging) used AuthConfig's `http://localhost:3000`, the phone itself, so its
/// deletion never reached a server; it now goes to staging, which accepts development sessions.
@Suite struct AccountOriginTests {
    @Test func productionKeepsCmuxCom() {
        let overrides = CmuxMobileAuthModel.accountOriginOverrides(launchOverride: nil, developmentStack: false)
        #expect(overrides.isEmpty)
        #expect(AuthConfig(environment: .production, overrides: overrides).apiBaseURL == "https://cmux.com")
    }

    @Test func aDevelopmentBuildDeletesThroughStagingNotLocalhost() {
        let overrides = CmuxMobileAuthModel.accountOriginOverrides(launchOverride: nil, developmentStack: true)
        let config = AuthConfig(environment: .development, overrides: overrides)
        #expect(config.apiBaseURL == "https://cmux-staging.vercel.app")
        #expect(!config.apiBaseURL.contains("localhost"))
    }

    @Test func aLaunchOverrideNamesAnotherOriginForADevelopmentBuildOnly() {
        #expect(CmuxMobileAuthModel.accountOriginOverrides(launchOverride: "https://web.s3.wdev.cmux.dev", developmentStack: true)
                == ["ApiBaseURL": "https://web.s3.wdev.cmux.dev"])
        #expect(CmuxMobileAuthModel.accountOriginOverrides(launchOverride: "https://web.s3.wdev.cmux.dev", developmentStack: false).isEmpty)
    }

    @Test func aMalformedOverrideKeepsStaging() {
        for bad in ["", "ftp://x.dev", "https://x.dev/api", "https://x.dev?a=1", "not a url"] {
            #expect(CmuxMobileAuthModel.accountOriginOverrides(launchOverride: bad, developmentStack: true)
                    == ["ApiBaseURL": CmuxMobileAuthModel.developmentAccountOrigin], "\(bad)")
        }
    }
}
#endif
