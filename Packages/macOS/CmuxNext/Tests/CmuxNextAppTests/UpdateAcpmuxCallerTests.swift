import CmuxNextCompat
import Foundation
@testable import CmuxNextUpdater
import Testing

/// An app update replaces the bundle's `acpmux`, and the daemon's swap names its caller from
/// `<acpmux home>/update.caller`: the updater writes it before it installs (the swap said "caller unknown").
@MainActor @Suite(.serialized) struct UpdateAcpmuxCallerTests {
    private static func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("acpmux-caller-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func theRecordIsTheShapeAcpmuxReads() throws {
        let data = try #require(UpdateAcpmuxCaller.record(host: "mac-a", fromBuild: "101", toBuild: "102"))
        #expect(String(decoding: data, as: UTF8.self)
            == #"{"from":"101","host":"mac-a","session":null,"to":"102","tool":"app updater"}"#)
    }

    @Test func theHostNameIsShortAndLowercase() {
        #expect(UpdateAcpmuxCaller.shortHostName("Mac-A.local") == "mac-a")
    }

    @Test func homesAreTheBuildsOwnTheCustomOneAndEachChiefsOnce() throws {
        let user = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: user) }
        let build = BuildIdentity(bundleID: BuildIdentity.nightlyBundleID, bundledTag: nil)
        let chief = BuildIdentity.chiefHomesRoot(userHome: user).appendingPathComponent("default/acpmux", isDirectory: true)
        try FileManager.default.createDirectory(at: chief, withIntermediateDirectories: true)
        let shared = user.appendingPathComponent(".acpmux", isDirectory: true)
        let homes = UpdateAcpmuxCaller.homes(build: build, userHome: user, environment: ["ACPMUX_HOME": shared.path])
        #expect(homes.map(\.standardizedFileURL.path) == [shared.standardizedFileURL.path, chief.standardizedFileURL.path])
    }

    @Test func anInstallWritesTheRecordIntoEveryHostHomeBeforeItInstalls() throws {
        let home = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let identity = UpdateBuildIdentity(bundleIdentifier: "com.cmuxterm.app.debug.acpmux-caller", shortVersion: "1.0.0", build: "101",
                                           minimumSystemVersion: nil, infoFeedURL: nil, hasPublicKey: false)
        let defaults = UserDefaults(testSuiteName: "UpdateAcpmuxCallerTests.\(UUID().uuidString)")!
        let updater = UpdaterService(identity: identity, policy: ManagedUpdatePolicy { false }, defaults: defaults,
                                     enableSparkle: false, recordsUpdates: false)
        updater.acpmuxCallerHomes = { [home] in [home] }
        updater.updaterWillInstallUpdate(build: "102")
        let text = try String(contentsOf: home.appendingPathComponent("update.caller"), encoding: .utf8)
        let object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(object["tool"] as? String == "app updater")
        #expect(object["from"] as? String == "101")
        #expect(object["to"] as? String == "102")
        #expect(object["host"] as? String == UpdateAcpmuxCaller.shortHostName(UpdateAcpmuxCaller.kernelHostName()))
        let mode = try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent("update.caller").path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }
}
