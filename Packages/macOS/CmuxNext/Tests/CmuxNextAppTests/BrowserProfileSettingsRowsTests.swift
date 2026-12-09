import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBrowser
import Foundation
import Testing

/// Settings > Browser Profiles: New Browser Profile never repeats a name (three rows all read
/// "Profile 3"), and the Default badge goes on the profile new tabs open in, by the same cascade
/// the browser runs, not on whichever profile is named "Default".
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct BrowserProfileSettingsRowsTests {
    private func loadedServices() async throws -> (AppServices, URL) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let book = FileManager.default.temporaryDirectory.appending(path: "cn-bp-rows-\(UUID().uuidString.prefix(8))")
        services.browserProfiles.load(directory: book)
        try await DeleteProfileDerivedStoresTests.until { services.browserProfiles.isLoaded }
        return (services, book)
    }

    @Test func newBrowserProfileSkipsANameStillInUseAfterADelete() async throws {
        let (services, book) = try await loadedServices()
        defer { try? FileManager.default.removeItem(at: book) }
        let profiles = services.browserProfiles
        let before = Set(profiles.ordered.map(\.id))
        for _ in 0..<2 { #expect(services.registry.perform("browserProfile.new", invocation: ActionInvocation(origin: .user))) }
        let made = profiles.ordered.filter { !before.contains($0.id) }
        #expect(made.count == 2)
        // Delete the first new one: the count drops, the second one's name stays.
        let first = try #require(made.first)
        let target = ActionTargetRef(kind: .browserProfile, id: first.id)
        #expect(services.registry.perform("browserProfile.delete", invocation: ActionInvocation(target: target).confirmed()))
        #expect(services.registry.perform("browserProfile.new", invocation: ActionInvocation(origin: .user)))
        let names = profiles.ordered.map(\.name)
        #expect(Set(names).count == names.count, "New Browser Profile repeated a name: \(names)")
    }

    @Test func theDefaultBadgeFollowsTheNewTabCascade() async throws {
        let (services, book) = try await loadedServices()
        defer { try? FileManager.default.removeItem(at: book) }
        let rows = SettingsWindowService(services: services).browserProfiles
        // No space or workspace default: new tabs open in the built-in profile, and only it.
        let marked = rows.filter(\.isNewTabDefault).map(\.id)
        #expect(marked == [BrowserProfileRecord.defaultID])
        #expect(marked == [services.browserProfiles.effectiveProfile(forWorkspace: nil)])
    }
}
