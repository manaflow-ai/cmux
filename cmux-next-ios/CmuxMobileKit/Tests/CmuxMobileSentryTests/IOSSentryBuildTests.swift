import Foundation
import Testing

@testable import CmuxMobileSentry

@Suite struct IOSSentryBuildTests {
    private let dsn = "https://0123456789abcdef@o123.ingest.us.sentry.io/456"

    @Test func aValidDSNStays() {
        #expect(IOSSentryBuild(config: .testFlight, dsn: dsn, version: "1.2.0", build: "450").dsn == dsn)
        #expect(IOSSentryBuild(config: .testFlight, dsn: "  \(dsn)\n", version: "1.2.0", build: "450").dsn == dsn)
    }

    @Test(arguments: [
        nil, "", "   ",
        "$(CMUX_SENTRY_DSN)",
        "https:", "https://", "https:///456",
        "http://key@o1.ingest.sentry.io/2",
        "https://o1.ingest.sentry.io/2",
        "https://key@o1.ingest.sentry.io",
        "not a dsn",
    ] as [String?])
    func noDSNMeansSentryIsOff(raw: String?) {
        let build = IOSSentryBuild(config: .testFlight, dsn: raw, version: "1.2.0", build: "450")
        #expect(build.dsn == nil)
        #expect(build.options == nil)
    }

    @Test func theOptionsNameTheReleaseDistAndChannel() throws {
        let options = try #require(IOSSentryBuild(config: .appStore, dsn: dsn, version: "1.0.0", build: "7").options)
        #expect(options.release == "cmux-ios@1.0.0+7")
        #expect(options.dist == "7")
        #expect(options.environment == "production")
        #expect(options.dsn == dsn)
    }

    @Test func theBundleSuppliesDSNVersionAndBuild() throws {
        let build = IOSSentryBuild(config: .debug, bundle: .main)
        // The test host's bundle has no CmuxSentryDSN: a build without one never starts Sentry.
        #expect(build.dsn == nil)
        #expect(!build.version.isEmpty)
        #expect(!build.build.isEmpty)
    }
}
