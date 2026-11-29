import AppKit
@testable import CmuxNextHomeEngine
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// The Chief profile card's Computer tab (cmux issue 31488): the Chief's own computer, shown
/// only with a paid plan once the Chief has set one up; while it runs its screen refreshes for as
/// long as the card is open, and asleep it is never read.
@MainActor @Suite(.serialized) struct HomeChiefComputerTests {
    @Test func theSectionNeedsAPaidPlanAndAChiefThatUsedAComputer() {
        let running = HomeChiefComputer.Status(used: true, computer: ("vm-1", "running"))
        #expect(HomeChiefComputer(status: running, paid: false, chief: "Ada") == nil)
        #expect(HomeChiefComputer(status: .init(used: false, computer: nil), paid: true, chief: "Ada") == nil)
        #expect(HomeChiefComputer(status: nil, paid: true, chief: "Ada") == nil)
        #expect(HomeChiefComputer(status: running, paid: true, chief: "Ada")
            == HomeChiefComputer(machineID: "vm-1", title: "Ada’s screen", state: .live))
        // Used once, gone now (the sandbox's TTL ended): no section, so the tab offers a new one.
        #expect(HomeChiefComputer(status: .init(used: true, computer: nil), paid: true, chief: "Ada") == nil)
    }

    /// The app-server machine list carries no plan limits, so the Mac does not know the plan: the
    /// section is then left to the server's status, and only a known unpaid plan shows the paywall.
    @Test func anUnknownPlanLeavesTheSectionToTheServer() {
        #expect(HomeChiefComputer.planAllows(paysForCloud: nil))
        #expect(HomeChiefComputer.planAllows(paysForCloud: true))
        #expect(!HomeChiefComputer.planAllows(paysForCloud: false))
        // Every paid grant gets a Chief's computer, classic and cmux NEXT (a NEXT Pro subscriber reads `next_pro`,
        // cmux issue 66018); free, the NEXT entry plans and unknown plans do not.
        for plan in ["go", "pro", "max", "founders", "team", "Pro", "next_plus", "next_pro", "next_max"] {
            #expect(HomeChiefComputer.planAllows(planId: plan), "\(plan)")
        }
        for plan in ["free", "none", "next_intro", "next_taste", "enterprise"] { #expect(!HomeChiefComputer.planAllows(planId: plan), "\(plan)") }
        #expect(HomeChiefComputer.planAllows(planId: nil))
    }

    /// cmux issue 59902: a Team account's plan reads `team` (`cloud.plan.get`), and its Computer tab showed
    /// "Chief gets its own computer with cmux Cloud" with Upgrade instead of the computer.
    @Test func aTeamPlanGetsTheComputerNotTheUpsell() {
        #expect(HomeChiefComputer.planAllows(planId: "team"))
        #expect(HomeChiefProfileView.gate(paid: HomeChiefComputer.planAllows(planId: "team"), cloudChief: true, hasComputer: false) == .notSetUp)
        #expect(HomeChiefProfileView.gate(paid: HomeChiefComputer.planAllows(planId: "team"), cloudChief: true, hasComputer: true) == nil)
    }

    /// A plan read that failed is not a free plan: the tab says so, unless the Chief's computer already shows.
    @Test func anUnreadablePlanIsNotAPaywall() {
        #expect(HomeChiefProfileView.gate(paid: true, cloudChief: true, hasComputer: false, planUnreadable: true) == .planUnreadable)
        #expect(HomeChiefProfileView.gate(paid: true, cloudChief: false, hasComputer: false, planUnreadable: true) == .planUnreadable)
        #expect(HomeChiefProfileView.gate(paid: true, cloudChief: true, hasComputer: true, planUnreadable: true) == nil)
    }

    @Test func freestyleStatesMapToTheSectionsStates() {
        #expect(HomeChiefComputer.state(of: "running") == .live)
        for asleep in ["paused", "suspended", "stopped"] { #expect(HomeChiefComputer.state(of: asleep) == .asleep) }
        #expect(HomeChiefComputer.state(of: "starting") == .waking)
        #expect(HomeChiefComputer.state(of: "failed") == .unavailable)
    }

    @Test func theRouteAnswerParses() throws {
        let body = Data(#"{"ok":true,"value":{"used":true,"computer":{"id":"vm-9","state":"paused","name":null},"screen":{"width":1280,"height":800}}}"#.utf8)
        #expect(HomeChiefComputer.Status(json: body) == .init(used: true, computer: ("vm-9", "paused")))
        #expect(HomeChiefComputer.Status(json: Data(#"{"ok":true,"value":{"used":false,"computer":null}}"#.utf8)) == .init(used: false, computer: nil))
        #expect(HomeChiefComputer.Status(json: Data(#"{"ok":false,"error":{"code":"not_found"}}"#.utf8)) == nil)
        // The Cloud service's plan answer and a computer being made (Set Up Computer).
        let making = Data(#"{"ok":true,"value":{"used":false,"entitled":true,"provisioning":true,"computer":null}}"#.utf8)
        #expect(HomeChiefComputer.Status(json: making) == .init(used: false, computer: nil, entitled: true, provisioning: true))
        // A background provision that failed.
        let failed = Data(#"{"ok":true,"value":{"used":false,"entitled":true,"provision_error":"the desktop did not install","computer":null}}"#.utf8)
        #expect(HomeChiefComputer.Status(json: failed) == .init(used: false, computer: nil, entitled: true, provisionError: "the desktop did not install"))
    }

    @Test func aRunningComputerRefreshesOnlyWhileTheCardIsOpen() async throws {
        let rig = Rig(status: .init(used: true, computer: ("vm", "running")))
        #expect(rig.section.isHidden)
        rig.section.open()
        await until { rig.section.frames >= 1 }
        try await rig.tick(HomeChiefComputerSection.frameInterval)
        await until { rig.section.frames >= 2 }
        try await rig.tick(HomeChiefComputerSection.frameInterval)
        await until { rig.section.frames >= 3 }
        #expect(!rig.section.isHidden)
        #expect(rig.section.shown?.title == "Ada’s screen")
        #expect(rig.section.screen.layer?.contents != nil)
        rig.section.close()
        let shots = rig.feed.screens
        rig.clock.advance(by: .seconds(60))
        await settle()
        #expect(rig.feed.screens == shots)
        #expect(rig.section.screen.layer?.contents == nil)
    }

    @Test func anAsleepComputerIsNeverRead() async throws {
        let rig = Rig(status: .init(used: true, computer: ("vm", "suspended")))
        rig.section.open()
        await until { rig.section.shown?.state == .asleep }
        try await rig.tick(HomeChiefComputerSection.statusInterval)
        await until { rig.feed.statuses >= 2 }
        await settle()
        #expect(rig.feed.screens == 0)
        #expect(!rig.section.isHidden)
        // It wakes: the next status read starts the frames.
        rig.feed.status = .init(used: true, computer: ("vm", "running"))
        try await rig.tick(HomeChiefComputerSection.statusInterval)
        await until { rig.section.frames >= 1 }
        rig.section.close()
    }

    /// cmux issue 66880: one failed status read made the running screen "unavailable", which dropped its frame
    /// and its stream, so it came back as "Connecting…". A screen with a picture rides out three in a row.
    @Test func aLiveScreenRidesOutFailedStatusReadsThenSaysUnavailable() async throws {
        let rig = Rig(status: .init(used: true, computer: ("vm", "running")))
        rig.section.open()
        await until { rig.section.frames >= 1 }
        rig.feed.status = nil
        // The state is read again once a status interval of frames has passed.
        for read in 2...4 {
            for _ in 0..<9 { try await rig.tick(HomeChiefComputerSection.frameInterval) }
            await until { rig.feed.statuses >= read }
            #expect(rig.section.shown?.state == .live, "failed read \(read - 1) keeps the screen live")
            #expect(rig.section.screen.image != nil, "and its frame: no Connecting…")
            #expect(rig.section.message.isHidden)
        }
        for _ in 0..<9 { try await rig.tick(HomeChiefComputerSection.frameInterval) }
        await until { rig.feed.statuses >= 5 }
        #expect(!rig.section.isHidden)
        #expect(rig.section.shown?.state == .unavailable, "the fourth failed read in a row says it is not reached")
        rig.section.close()
    }

    @Test func aFailedStatusReadWithNoPictureSaysUnavailable() async throws {
        let rig = Rig(status: .init(used: true, computer: ("vm", "running")), image: false)
        rig.section.open()
        await until { rig.feed.screens >= 1 }
        rig.feed.status = nil
        for _ in 0..<9 { try await rig.tick(HomeChiefComputerSection.frameInterval) }
        await until { rig.feed.statuses >= 2 }
        #expect(!rig.section.isHidden)
        #expect(rig.section.shown?.state == .unavailable)
        rig.section.close()
    }

    @Test func noPaidPlanHidesTheSectionAndReadsNoScreen() async {
        let rig = Rig(status: .init(used: true, computer: ("vm", "running")), paid: false)
        rig.section.open()
        await until { rig.feed.statuses >= 1 }
        await settle()
        #expect(rig.section.isHidden)
        #expect(rig.feed.screens == 0)
        rig.section.close()
    }

    @Test func showingAndHidingResizesTheCard() async throws {
        let rig = Rig(status: .init(used: true, computer: ("vm", "paused")))
        var resizes = 0
        rig.section.onResize = { resizes += 1 }
        rig.section.open()
        await until { rig.section.shown != nil }
        #expect(resizes == 1)
        rig.feed.status = .init(used: false, computer: nil)
        try await rig.tick(HomeChiefComputerSection.statusInterval)
        await until { rig.section.shown == nil }
        #expect(resizes == 2)
        #expect(rig.section.isHidden)
        rig.section.close()
    }

    // MARK: Rig

    @MainActor final class Feed {
        var status: HomeChiefComputer.Status?
        var statuses = 0
        var screens = 0
        let image: CGImage?

        init(status: HomeChiefComputer.Status?, image: Bool = true) {
            self.status = status
            let context = CGContext(data: nil, width: 16, height: 10, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            self.image = image ? context?.makeImage() : nil
        }
    }

    @MainActor struct Rig {
        let feed: Feed
        let clock = ManualClock()
        let section = HomeChiefComputerSection()

        init(status: HomeChiefComputer.Status?, paid: Bool = true, image: Bool = true) {
            let feed = Feed(status: status, image: image)
            self.feed = feed
            section.source = .init(paid: { paid }, chief: { "Ada" },
                                   status: { feed.statuses += 1; return feed.status },
                                   screen: { feed.screens += 1; return feed.image },
                                   clock: clock)
        }

        /// The next read is due: waits for the section's timer, then moves the clock by `interval`.
        func tick(_ interval: Duration) async throws {
            try await clock.waitForSleeper()
            clock.advance(by: interval)
        }
    }

    /// Lets the section's loop catch up: a bounded number of turns, no clock.
    private func until(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<2_000 where !condition() { await Task.yield() }
        #expect(condition())
    }

    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }
}
