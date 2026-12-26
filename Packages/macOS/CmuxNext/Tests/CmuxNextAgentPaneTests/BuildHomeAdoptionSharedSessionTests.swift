import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The 2.0.0 update restored chat tabs bound to sessions the release acpmux home never held (feedback
/// restored-chats-dead): the release app runs the shared `cmux-app` daemon session an RC or NIGHTLY that adopted it
/// ran too, and nothing at launch copied those chats in. The launch step now runs for every build of that session.
struct BuildHomeAdoptionSharedSessionTests {
    @Test func theReleaseBuildRunsTheLaunchStep() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(BuildHomeAdoption.sharesAppSession(bundleID: "com.cmuxterm.app", userHome: home))
    }

    @Test func aChannelBuildRunsItOnlyOnceItAdoptedTheSharedSession() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(!BuildHomeAdoption.sharesAppSession(bundleID: "com.cmuxterm.app.rc", userHome: home))
        let tags = home.appendingPathComponent("Library/Application Support/cmux-next/tags/rc", isDirectory: true)
        try FileManager.default.createDirectory(at: tags, withIntermediateDirectories: true)
        try Data().write(to: tags.appendingPathComponent("legacy-session-adopted"))
        #expect(BuildHomeAdoption.sharesAppSession(bundleID: "com.cmuxterm.app.rc", userHome: home))
        #expect(!BuildHomeAdoption.sharesAppSession(bundleID: "com.cmuxterm.app.staging", userHome: home))
    }

    @Test func otherBuildsDoNot() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        for bundle in ["com.cmuxterm.app.debug.my-tag", "com.cmuxterm.app.nightly.cmux-next", "com.example.other"] {
            #expect(!BuildHomeAdoption.sharesAppSession(bundleID: bundle, userHome: home), "\(bundle)")
        }
        #expect(!BuildHomeAdoption.sharesAppSession(bundleID: nil, userHome: home))
    }

    private func temporaryHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("shared-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
