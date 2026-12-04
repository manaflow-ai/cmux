@testable import CmuxNextApp
import CmuxNextCrashReporting
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// A NIGHTLY on a Mac whose signed-in account is in the cmux team sends crash reports until the
/// person turns them off, so the people who build cmux see their own dogfood crashes after
/// crash reports became opt-in (#55065). Everyone else, and every other channel, stays off until
/// the person turns it on (``FreshInstallSendsNothingTests``).
@MainActor @Suite(.serialized) struct TeamNightlyCrashReportsTests {
    private func defaults() -> (UserDefaults, String) {
        let suite = "cn-team-nightly-\(UUID().uuidString)"
        return (UserDefaults(testSuiteName: suite)!, suite)
    }

    private func reporter(bundleID: String, defaults: UserDefaults) -> CrashReporter {
        CrashReporter.forThisLaunch(bundleID: bundleID, info: ["CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "1"],
                                    defaults: defaults, managed: FixedManagedPreferenceReader(ManagedPreferences()),
                                    environment: [:], processName: "cmux", isDebugBuild: false)
    }

    private let member = CrashTeamMember(id: "u1", name: "Lawrence")

    @Test func aTeamMembersNightlySendsCrashReportsWithNoChoiceMade() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!reporter(bundleID: "com.cmuxterm.app.nightly", defaults: defaults).policy.shouldStart, "no team member yet")
        CrashReportIdentity.recordTeamMember(member, in: defaults)
        #expect(reporter(bundleID: "com.cmuxterm.app.nightly", defaults: defaults).policy.shouldStart)
        #expect(reporter(bundleID: "com.cmuxterm.app.nightly.mytag", defaults: defaults).policy.shouldStart)
        #expect(!CrashReportingPolicy.telemetryOptIn(in: defaults), "analytics and hang report invitations stay off")
    }

    @Test func otherChannelsStayOffForTeamMembers() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        CrashReportIdentity.recordTeamMember(member, in: defaults)
        for bundleID in ["com.cmuxterm.app", "com.cmuxterm.app.rc", "com.cmuxterm.app.debug.tag"] {
            #expect(!reporter(bundleID: bundleID, defaults: defaults).policy.shouldStart, "\(bundleID)")
        }
    }

    @Test func thePersonsChoiceWins() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        CrashReportIdentity.recordTeamMember(member, in: defaults)
        defaults.set(false, forKey: CrashReportingPolicy.telemetryKey)
        #expect(!reporter(bundleID: "com.cmuxterm.app.nightly", defaults: defaults).policy.shouldStart)
        defaults.set(true, forKey: CrashReportingPolicy.telemetryKey)
        CrashReportIdentity.recordTeamMember(nil, in: defaults)
        #expect(reporter(bundleID: "com.cmuxterm.app", defaults: defaults).policy.shouldStart)
    }

    @Test func signingOutOrLeavingTheTeamStopsIt() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        CrashReportIdentity.recordTeamMember(member, in: defaults)
        CrashReportIdentity.recordTeamMember(nil, in: defaults)
        #expect(defaults.object(forKey: CrashReportIdentity.cmuxTeamMemberKey) == nil)
        #expect(!reporter(bundleID: "com.cmuxterm.app.nightly", defaults: defaults).policy.shouldStart)
    }

    @Test func aLaunchKeepsTheRecordWhileTheAccountLoads() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        CrashReportIdentity.recordTeamMember(member, in: defaults)
        let record = CrashReportIdentity.TeamMemberRecord(defaults: defaults)
        record.note(.unknown)  // the saved session is still being restored at launch
        #expect(defaults.bool(forKey: CrashReportIdentity.cmuxTeamMemberKey), "a crash during startup must still send next launch")
        record.note(.member(member))
        record.note(.unknown)  // a teams reload shows no teams for a moment
        #expect(defaults.bool(forKey: CrashReportIdentity.cmuxTeamMemberKey))
        record.note(.notMember)  // sign-out
        #expect(defaults.object(forKey: CrashReportIdentity.cmuxTeamMemberKey) == nil)
    }

    @Test func aLaunchThatLoadsAnAccountOutsideTheTeamClearsTheRecord() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        CrashReportIdentity.recordTeamMember(member, in: defaults)
        let record = CrashReportIdentity.TeamMemberRecord(defaults: defaults)
        record.note(.unknown)
        record.note(.notMember)  // no member seen in this launch: the account left the team between launches
        #expect(!reporter(bundleID: "com.cmuxterm.app.nightly", defaults: defaults).policy.shouldStart)
    }

    @Test func membershipTellsLoadingApartFromNo() {
        typealias M = CrashReportIdentity.TeamMembership
        let cmux = CrashReportIdentity.cmuxTeamID
        func membership(_ signedIn: Bool, _ restoring: Bool, _ userID: String?, _ teams: [String]) -> M {
            CrashReportIdentity.membership(signedIn: signedIn, restoring: restoring, userID: userID, name: "Lawrence", email: nil, teamIDs: teams)
        }
        #expect(membership(true, false, "u1", [cmux, "other"]) == .member(member))
        #expect(membership(true, true, "u1", [cmux]) == .member(member), "a restored session with cached teams names its member")
        #expect(membership(false, true, nil, []) == .unknown, "the saved session is being restored")
        #expect(membership(true, false, "u1", []) == .unknown, "teams not loaded yet")
        #expect(membership(true, false, nil, [cmux]) == .unknown, "user not loaded yet")
        #expect(membership(true, false, "u1", ["other"]) == .notMember, "teams loaded without the cmux team")
        #expect(membership(false, false, "u1", [cmux]) == .notMember, "signed out")
    }

    @Test func theManagedPolicyStillWins() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        CrashReportIdentity.recordTeamMember(member, in: defaults)
        let forced = ManagedPreferences(forced: [CrashReportingPolicy.disableTelemetryPolicyKey: .bool(true)])
        let reporter = CrashReporter.forThisLaunch(bundleID: "com.cmuxterm.app.nightly",
                                                   info: ["CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "1"],
                                                   defaults: defaults, managed: FixedManagedPreferenceReader(forced),
                                                   environment: [:], processName: "cmux", isDebugBuild: false)
        #expect(!reporter.policy.shouldStart)
    }
}
