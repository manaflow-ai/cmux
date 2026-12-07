import CmuxMobileTransport
import Foundation
import Testing

/// The build a link's path report names (PROTOCOL.md "Link stats", `app`, `sha`, `cfg`), so two
/// builds' numbers can be read side by side: the bundle's version, build number and source commit,
/// and the configuration its bundle id ships from. Nothing of the phone or the person is in it.
@Suite struct LinkAppBuildTests {
    @Test func readsTheBundlesVersionBuildAndCommit() {
        let build = LinkAppBuild(
            info: ["CFBundleShortVersionString": "1.2.0", "CFBundleVersion": "812",
                   "CmuxMobileSourceCommit": "1d31410dac948d9e0f1d31410dac948d9e0f1d31", "CFBundleName": "cmux"],
            bundleIdentifier: "dev.cmux.app.internal")
        #expect(build == LinkAppBuild(version: "1.2.0", build: "812",
                                      commit: "1d31410dac948d9e0f1d31410dac948d9e0f1d31", config: "TestFlight"))
    }

    /// A local build has no source commit and may have no version: those parts are empty, which the
    /// Rust link leaves out of the report (`AppBuild::parse`), and the configuration is still named.
    @Test func aBundleWithoutThemNamesOnlyItsConfiguration() {
        let build = LinkAppBuild(info: ["CFBundleVersion": 812], bundleIdentifier: "dev.cmux.mobile.my-tag")
        #expect(build == LinkAppBuild(version: "", build: "", commit: "", config: "Debug"))
    }

    @Test(arguments: [
        ("com.cmux.app", "AppStore"),
        ("com.cmux.app.beta", "Beta"),
        ("dev.cmux.app.internal", "TestFlight"),
        ("dev.cmux.mobile.prod", "Production"),
        ("dev.cmux.mobile", "Debug"),
        ("", "Debug"),
    ])
    func theConfigurationFollowsTheBundleID(bundleID: String, config: String) {
        #expect(LinkAppBuild.config(bundleIdentifier: bundleID) == config)
    }
}
