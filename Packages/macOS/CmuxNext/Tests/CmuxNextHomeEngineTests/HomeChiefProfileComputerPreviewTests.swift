import AppKit
@testable import CmuxNextHomeEngine
import Foundation
import Testing

@MainActor @Suite(.serialized) struct HomeChiefProfileComputerPreviewTests {
    private static func profile() -> HomeChiefProfileView {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("chief-preview-\(UUID().uuidString)")
        let card = HomeChiefSettingsView(muxHome: home, source: HomeChiefLocalEngine(files: HomeChiefFiles(muxHome: home), connection: { nil }))
        return HomeChiefProfileView(settings: card)
    }

    @Test(arguments: [true, false], [true, false])
    func aProfileShowsTheComputerOnlyWithAPaidPlanAndPriorUse(paid: Bool, used: Bool) async throws {
        let profile = Self.profile()
        var read = false
        var frames = 0
        profile.computer.source = .init(paid: { paid }, chief: { "mario" }, status: {
            .init(used: used, computer: ("computer", "paused"))
        }, screen: {
            frames += 1
            return nil
        })
        let refresh = profile.computer.onStatus
        profile.computer.onStatus = { refresh(); read = true }
        let window = Self.window(profile)
        defer { window.close() }
        await until { read }
        #expect(read, "opening the profile reads the computer status")
        let eligible = paid && used
        #expect(profile.computer.isDescendant(of: profile.column), "the screen belongs to the profile's scrollable content")
        #expect(profile.computerPane.isHidden == !eligible)
        #expect(profile.computer.isHiddenOrHasHiddenAncestor == !eligible)
        #expect(profile.computer.watchesScreen == eligible)
        #expect(profile.settings?.isHidden == false)
        #expect(profile.settings?.sections[.settings].isHidden == false)
        #expect(profile.gateBox.isHidden, "an ineligible profile does not show a computer upsell or setup card")
        #expect(frames == 0, "opening the profile does not wake a sleeping computer")
        profile.hostShows = false
        #expect(!profile.computer.isOpen, "closing the profile stops its computer reads")
    }

    @Test func theProfileStreamsAndExpandsItsExistingComputer() async {
        let profile = Self.profile()
        var frames = 0
        var expanded = 0
        profile.onExpand = { expanded += 1 }
        profile.computer.source = .init(paid: { true }, chief: { "mario" }, status: {
            .init(used: true, computer: ("computer", "running"))
        }, screen: {
            frames += 1
            return nil
        })
        let window = Self.window(profile)
        defer { window.close() }
        await until { frames > 0 }
        #expect(frames > 0, "a running computer streams from the open profile")
        #expect(!profile.computer.expandButton.isHiddenOrHasHiddenAncestor)
        profile.computer.expandButton.performClick(nil)
        #expect(expanded == 1, "Expand uses the desktop navigation already wired to the profile")
        profile.hostShows = false
        #expect(!profile.computer.isOpen)
    }

    private static func window(_ profile: HomeChiefProfileView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 344, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = profile
        return window
    }

    private func until(_ condition: () -> Bool) async {
        for _ in 0..<5000 where !condition() { await Task.yield() }
    }
}
