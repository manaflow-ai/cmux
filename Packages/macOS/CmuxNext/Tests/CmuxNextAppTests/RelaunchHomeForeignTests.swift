import Foundation
@testable import CmuxNextUpdater
import Testing

/// A NIGHTLY switched builds while running with `HOME=/var/root`, and the
/// relaunch passed `--env HOME=/var/root` to `open`, so the new build and its acpmux daemon could
/// not read `~/.config/cmux/codex-broker/access.json`. A home another
/// account owns must come back as the account's own home; a scratch home the account owns stays.
@Suite struct RelaunchHomeForeignTests {
    private static let account = "/Users/cmux"
    private static let owners: [String: uid_t] = ["/var/root": 0, "/Users/cmux": 501, "/private/tmp/drill": 501]
    private static func owner(_ path: String) -> uid_t? { owners[path] }

    @Test func rootsHomeBecomesTheAccountsHome() {
        let options = RelaunchHome.openArguments(environment: ["HOME": "/var/root"], accountHome: Self.account,
                                                 uid: 501, owner: Self.owner)
        #expect(options == ["--env", "HOME=/Users/cmux"])
        #expect(!options.contains("HOME=/var/root"))
    }

    @Test func foreignFixedHomeBecomesTheAccountsHomeToo() {
        let options = RelaunchHome.openArguments(environment: ["HOME": "/var/root", "CFFIXED_USER_HOME": "/var/root"],
                                                 accountHome: Self.account, uid: 501, owner: Self.owner)
        #expect(options == ["--env", "HOME=/Users/cmux", "--env", "CFFIXED_USER_HOME=/Users/cmux"])
    }

    @Test func aScratchHomeTheAccountOwnsIsKept() {
        let options = RelaunchHome.openArguments(environment: ["HOME": "/private/tmp/drill", "CFFIXED_USER_HOME": "/private/tmp/drill"],
                                                 accountHome: Self.account, uid: 501, owner: Self.owner)
        #expect(options == ["--env", "HOME=/private/tmp/drill", "--env", "CFFIXED_USER_HOME=/private/tmp/drill"])
    }

    @Test func theAccountsOwnHomePassesNothing() {
        #expect(RelaunchHome.openArguments(environment: ["HOME": Self.account], accountHome: Self.account,
                                           uid: 501, owner: Self.owner).isEmpty)
    }

    @Test func rootKeepsAnyHome() {
        #expect(!RelaunchHome.isForeign("/Users/cmux", uid: 0, owner: Self.owner))
        #expect(RelaunchHome.isForeign("/var/root", uid: 501, owner: Self.owner))
        #expect(!RelaunchHome.isForeign("/nonexistent/new home", uid: 501, owner: Self.owner))
    }

    /// The real filesystem: /var/root is root's, so for any other account it is foreign.
    @Test func realVarRootIsForeignForAnAccount() {
        guard getuid() != 0 else { return }
        #expect(RelaunchHome.isForeign("/var/root"))
        let options = RelaunchHome.openArguments(environment: ["HOME": "/var/root"], accountHome: "/Users/someone")
        #expect(options == ["--env", "HOME=/Users/someone"])
    }
}
