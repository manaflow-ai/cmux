import CmuxNextActions
import CmuxNextCompat
import CmuxNextDesign
@testable import CmuxNextSettings
import Foundation
import Testing

/// Settings > Privacy and Security > Send Crash Reports and Analytics says what the app does: on for
/// a cmux team member's NIGHTLY with no choice made (it sends crash reports, `TeamNightlyCrashReports`),
/// off everywhere else, and the person's own on or off is kept and wins at every later launch.
@MainActor @Suite(.serialized) struct TeamNightlyTelemetryRowTests {
    private let path = AnonymousTelemetryConsent.configPath

    private func settings(_ json: String, teamCrashReports: Bool, defaults: UserDefaults) async throws -> (SettingsController, URL) {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-team-row-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let url = home.appending(path: "cmux-next.json")
        try Data(json.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [],
                                          buildDefaults: .channel(downloadsAutomatically: true, teamCrashReports: teamCrashReports))
        await settings.reload()
        AnonymousTelemetryConsent.install(on: settings, defaults: defaults)
        return (settings, home)
    }

    private func defaults() -> (UserDefaults, String) {
        let suite = "cn-team-row-\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    private func shown(_ settings: SettingsController) throws -> Bool? {
        try #require(SettingsSchema.descriptor(for: path)).effectiveValue(in: settings.snapshot.root)?.boolValue
    }

    @Test func theRowIsOnForATeamNightlyAndOffElsewhere() async throws {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        for team in [true, false] {
            let (settings, home) = try await settings("{}", teamCrashReports: team, defaults: defaults)
            defer { try? FileManager.default.removeItem(at: home) }
            #expect(try shown(settings) == team)
            #expect(settings.fileRoot.value(at: path) == nil, "the build's default is never written to the shared file")
        }
    }

    @Test func theRuleIsOneForTheRowAndTheReporter() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let nightly = "com.cmuxterm.app.nightly"
        #expect(!TeamNightlyCrashReports.applies(in: defaults, bundleID: nightly, isDebugBuild: false), "not a team member")
        defaults.set(true, forKey: TeamNightlyCrashReports.memberKey)
        #expect(TeamNightlyCrashReports.applies(in: defaults, bundleID: nightly, isDebugBuild: false))
        #expect(TeamNightlyCrashReports.applies(in: defaults, bundleID: nightly + ".cmux-next", isDebugBuild: false))
        for other in ["com.cmuxterm.app", "com.cmuxterm.app.rc", "com.cmuxterm.app.debug.tag", "com.cmuxterm.app.nightlyx"] {
            #expect(!TeamNightlyCrashReports.applies(in: defaults, bundleID: other, isDebugBuild: false), "\(other)")
        }
        #expect(!TeamNightlyCrashReports.applies(in: defaults, bundleID: nightly, isDebugBuild: true), "a Debug compile is DEV")
        defaults.set(false, forKey: TeamNightlyCrashReports.choiceKey)
        #expect(!TeamNightlyCrashReports.applies(in: defaults, bundleID: nightly, isDebugBuild: false), "the person chose")
    }

    @Test func turningItOffOnATeamNightlyIsKeptAndStopsTheReports() async throws {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (settings, home) = try await settings("{}", teamCrashReports: true, defaults: defaults)
        defer { try? FileManager.default.removeItem(at: home) }
        try await settings.setSetting(at: path, to: .bool(false), by: .user)
        #expect(defaults.object(forKey: AnonymousTelemetryConsent.preferenceKey) as? Bool == false)
        #expect(settings.fileRoot.value(at: path) == .bool(false))
        #expect(try shown(settings) == false)
    }

    /// On a team NIGHTLY, on is the default: an on the person asks for (the palette, the CLI) is still
    /// their choice, kept in the file and the preference, so it holds after they leave the team.
    @Test func anOnAtTheDefaultIsStillThePersonsChoice() async throws {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (settings, home) = try await settings("{}", teamCrashReports: true, defaults: defaults)
        defer { try? FileManager.default.removeItem(at: home) }
        try await settings.setSetting(at: path, to: .bool(true), by: .user)
        #expect(defaults.object(forKey: AnonymousTelemetryConsent.preferenceKey) as? Bool == true)
        #expect(settings.fileRoot.value(at: path) == .bool(true))
    }

    /// Off at the default elsewhere is kept too: if the person later joins the team, the NIGHTLY
    /// still shows their off and sends nothing.
    @Test func anOffAtTheDefaultIsKept() async throws {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (settings, home) = try await settings("{}", teamCrashReports: false, defaults: defaults)
        defer { try? FileManager.default.removeItem(at: home) }
        try await settings.setSetting(at: path, to: .bool(false), by: .user)
        #expect(defaults.object(forKey: AnonymousTelemetryConsent.preferenceKey) as? Bool == false)
        #expect(settings.fileRoot.value(at: path) == .bool(false))
        #expect(!settings.isCustomized(try #require(SettingsSchema.descriptor(for: path))), "no Reset for the default's own value")
    }

    @Test func anOffInTheFileTurnsThePreferenceOffButAnOnNeverTurnsItOn() {
        let (defaults, suite) = defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        AnonymousTelemetryConsent.offFromFile(.object(["app": .object(["sendAnonymousTelemetry": .bool(true)])]), defaults: defaults)
        #expect(defaults.object(forKey: AnonymousTelemetryConsent.preferenceKey) == nil)
        AnonymousTelemetryConsent.offFromFile(.object(["app": .object(["sendAnonymousTelemetry": .bool(false)])]), defaults: defaults)
        #expect(defaults.object(forKey: AnonymousTelemetryConsent.preferenceKey) as? Bool == false)
        defaults.set(true, forKey: AnonymousTelemetryConsent.preferenceKey)
        AnonymousTelemetryConsent.offFromFile(.object(["app": .object(["sendAnonymousTelemetry": .bool(false)])]), defaults: defaults)
        #expect(defaults.object(forKey: AnonymousTelemetryConsent.preferenceKey) as? Bool == true, "the person's own choice wins over the file")
    }
}
