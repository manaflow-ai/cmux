import AppKit
import CmuxNextAgentPermissions
import CmuxNextBrowserImport
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextMacScreen
@testable import CmuxNextOnboarding
import Foundation
import Testing
@testable import CmuxNextApp

extension ComputerUseSetupWindowTests {
    @Test func fullDiskAccessDragsTheStagedHelperIntoTheSingleList() {
        let helper = URL(fileURLWithPath: "/mock/cmux Helper.app")
        var rechecks = 0
        let panel = HelperDragPanel(target: .fullDiskAccess(helper: helper), onBack: {}, onDrop: { rechecks += 1 })
        defer { panel.orderOut(nil) }
        #expect(panel.tile.appURL == helper)
        #expect(panel.tile.appURL != Bundle.main.bundleURL)
        #expect(panel.arrow.contentTintColor == NSColor.systemBlue)
        #expect(panel.tile.icon.image != nil)
        #expect(panel.line.stringValue.contains("cmux Helper"))
        #expect(panel.line.stringValue.contains(OnboardingStrings.fullDiskAccess))
        #expect(panel.follower.list == nil)
        #expect(panel.listBottom == nil)
        #expect(rechecks == 0)
        panel.tile.onDrop?()
        #expect(rechecks == 1)
    }

    @Test func fullDiskAccessHelpOnlyShowsOnRequestAndEndsOnReturnOrSkip() async {
        let services = MockOnboardingServices()
        let profile = BrowserSourceProfile(browser: .safari, directoryName: "Default", displayName: "Safari",
                                           path: URL(fileURLWithPath: "/mock/Safari"), availability: [.bookmarks: .needsFullDiskAccess, .history: .available])
        services.sources = [BrowserSource(browser: .safari, appURL: nil, profiles: [profile])]
        let model = OnboardingModel(services: services, step: .importData)
        let state = SetupModalState(model: model)
        defer { state.stop() }
        model.importer.browserFilter = nil
        let helper = URL(fileURLWithPath: "/mock/cmux Helper.app")
        var requests: [URL?] = []
        state.onFullDiskAccessHelp = { requests.append($0) }
        state.selectStep(.importData)
        for await ready in ObservationStream({ model.importer.phase == .ready }) where ready { break }
        #expect(!model.importer.isSelected(profile))
        #expect(model.importer.plan.items.isEmpty)
        state.openSafariFullDiskAccess()
        services.safariImportHelperURL = Bundle.main.bundleURL
        state.openSafariFullDiskAccess()
        #expect(requests.isEmpty)
        #expect(services.opened.isEmpty)

        services.safariImportHelperURL = helper
        state.openSafariFullDiskAccess()
        #expect(requests == [helper])
        #expect(services.opened == [.systemSettingsFullDiskAccess])
        state.windowBecameKey()
        for await ready in ObservationStream({ model.importer.phase == .ready }) where ready { break }
        #expect(services.detections == 2)
        #expect(requests == [helper, nil])
        #expect(model.importer.needsFullDiskAccess)

        state.openSafariFullDiskAccess()
        state.skipStep()
        state.openSafariFullDiskAccess()
        #expect(requests == [helper, nil, helper, nil])
        #expect(services.opened.count == 2)
        #expect(services.plans.isEmpty)
    }

    @Test func safariHelperMustLookInTheDetectedHome() {
        let directory = URL(fileURLWithPath: "/Users/example/Library/Safari", isDirectory: true)
        #expect(MacScreenHelper.matchesSafariDirectory(directory, home: "/Users/example/"))
        #expect(!MacScreenHelper.matchesSafariDirectory(directory, home: "/tmp/preview/home"))
        #expect(!MacScreenHelper.matchesSafariDirectory(directory.appending(path: "Other"), home: "/Users/example"))
    }

    @Test func droppingTheHelperKeepsTheGuideUntilSafariIsReadable() async {
        let services = MockOnboardingServices()
        let profile = BrowserSourceProfile(browser: .safari, directoryName: "Safari", displayName: "Safari",
                                           path: URL(fileURLWithPath: "/mock/Library/Safari"),
                                           availability: [.history: .needsFullDiskAccess])
        var source = BrowserSource(browser: .safari, appURL: nil, profiles: [profile], needsFullDiskAccess: true)
        services.sources = [source]
        let model = OnboardingModel(services: services, step: .importData)
        let importer = model.importer
        importer.detect()
        for await ready in ObservationStream({ importer.phase == .ready }) where ready { break }
        let canReadBeforeGrant = await importer.recheckSafariAccess()
        #expect(!canReadBeforeGrant)
        #expect(importer.needsFullDiskAccess)
        source.applySafariAccess(bookmarks: false, history: true)
        services.sources = [source]
        let unlocked = await importer.recheckSafariAccess()
        #expect(unlocked)
        #expect(!importer.needsFullDiskAccess)
        #expect(services.detections == 3)
        #expect(services.plans.isEmpty)
        #expect(services.opened.isEmpty)
    }

    @Test func delayedSafariGrantOnlyRescansTheListAfterConfirmation() async {
        let services = MockOnboardingServices()
        services.safariImportHelperURL = URL(fileURLWithPath: "/mock/cmux Helper.app")
        let directory = URL(fileURLWithPath: "/mock/Library/Safari")
        let profile = BrowserSourceProfile(browser: .safari, directoryName: "Safari", displayName: "Safari",
                                           path: directory, availability: [.history: .needsFullDiskAccess])
        var source = BrowserSource(browser: .safari, appURL: nil, profiles: [profile], needsFullDiskAccess: true)
        services.sources = [source]
        let model = OnboardingModel(services: services, step: .importData)
        let importer = model.importer
        importer.detect()
        for await ready in ObservationStream({ importer.phase == .ready }) where ready { break }
        var probes: [URL] = []
        services.safariProbe = { [weak services] url in
            probes.append(url)
            guard probes.count == 3 else { return false }
            source.applySafariAccess(bookmarks: false, history: true)
            services?.sources = [source]
            return true
        }
        let denied = await importer.waitForSafariAccess(delays: [.zero])
        #expect(!denied)
        #expect(importer.needsFullDiskAccess)
        #expect(services.detections == 1)
        let cancelled = Task { await importer.waitForSafariAccess(delays: [.seconds(1)]) }
        cancelled.cancel()
        #expect(await cancelled.value == false)
        let granted = await importer.waitForSafariAccess(delays: [.zero, .zero, .zero])
        #expect(granted)
        #expect(probes == [directory, directory, directory])
        #expect(services.detections == 2)
        #expect(!importer.needsFullDiskAccess)
        #expect(services.plans.isEmpty)
    }

    @Test func returningFromSettingsUnlocksOnlyConfirmedSafariStores() async {
        let services = MockOnboardingServices()
        services.safariImportHelperURL = URL(fileURLWithPath: "/mock/cmux Helper.app")
        let profile = BrowserSourceProfile(browser: .safari, directoryName: "Safari", displayName: "Safari",
                                           path: URL(fileURLWithPath: "/mock/Library/Safari"),
                                           availability: [.bookmarks: .needsFullDiskAccess, .history: .needsFullDiskAccess,
                                                          .cookies: .needsFullDiskAccess])
        var source = BrowserSource(browser: .safari, appURL: nil, profiles: [profile], needsFullDiskAccess: true)
        source.applySafariAccess(bookmarks: false, history: false)
        #expect(source.needsFullDiskAccess)
        services.sources = [source]
        let model = OnboardingModel(services: services, step: .importData)
        let state = SetupModalState(model: model)
        defer { state.stop() }
        model.importer.browserFilter = nil
        state.selectStep(.importData)
        for await ready in ObservationStream({ model.importer.phase == .ready }) where ready { break }
        state.openSafariFullDiskAccess()
        source.applySafariAccess(bookmarks: true, history: false)
        services.sources = [source]
        state.windowBecameKey()
        for await ready in ObservationStream({ model.importer.phase == .ready }) where ready { break }
        #expect(!model.importer.needsFullDiskAccess)
        #expect(model.importer.profiles.first?.availability(of: .bookmarks) == .available)
        #expect(model.importer.profiles.first?.availability(of: .history) == .absent)
        #expect(model.importer.profiles.first?.availability(of: .cookies) == .absent)
        state.openSafariFullDiskAccess()
        #expect(services.opened.count == 1)
        #expect(services.plans.isEmpty)
    }
}
