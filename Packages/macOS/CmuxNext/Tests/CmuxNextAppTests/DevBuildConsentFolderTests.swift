import CmuxNextCompat
@testable import CmuxNextServer
import Foundation
import Testing

/// A DEV build watches the consent its own acpmux keeps; every shipped build watches the account's.
struct DevBuildConsentFolderTests {
    private func folder(_ bundleID: String?, tag: String? = nil) throws -> String {
        let account = String(cString: try #require(getpwuid(geteuid())?.pointee.pw_dir))
        let folder = try #require(MachineConsentChanges.folder(of: BuildIdentity(bundleID: bundleID, bundledTag: tag))).path
        try #require(folder.hasPrefix(account + "/"))
        return String(folder.dropFirst(account.count + 1))
    }

    @Test(arguments: ["com.cmuxterm.app.debug.openmac", "com.cmuxterm.app.debug", "com.cmuxterm.app.staging.a",
                      "com.cmuxterm.app.nightly.side-openmac-0a1b2c"])
    func aDevBuildHasItsOwn(_ bundleID: String) throws {
        #expect(try folder(bundleID) == ".acpmux/builds/\(bundleID)/machine-consent")
    }

    @Test func twoTagsOfOneBundleHaveTheirOwn() throws {
        #expect(try folder("com.cmuxterm.app.debug", tag: "a") != folder("com.cmuxterm.app.debug", tag: "b"))
    }

    @Test(arguments: ["com.cmuxterm.app", "com.cmuxterm.app.rc", "com.cmuxterm.app.nightly", "com.cmuxterm.app.nightly.cmux-next",
                      "com.cmuxterm.app.nightly.cmux-next-stable", "com.cmuxterm.app.staging", nil])
    func everyShippedBuildSharesTheAccounts(_ bundleID: String?) throws {
        #expect(try folder(bundleID) == ".acpmux/machine-consent")
    }
}
