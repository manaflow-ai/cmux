import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
import CmuxNextTabs
import Foundation
import Testing

/// A TAB TITLE READS ITS OWN TAB (2026-12-04: in a session of about 1,200 workspaces, a change of one Cloud-fronted chat
/// named every workspace again). Every tab's title (the strip, each sidebar row, each workspace's link places, Search
/// Tabs' titles) and every workspace's label asked the Cloud fronts as a whole (`CloudFrontedChats.isEmpty`, `fronts`),
/// so one front woke the title of every tab of the session. A title now reads only its own tab's front
/// (`CloudFrontedChats.front(ofTab:machine:)`).
///
/// Each step runs in two whole windows of ``ActionWakesSession`` (its link places and control snapshot publisher
/// started) that differ only in the number of other workspaces: the observation trackings a step wakes must be the same
/// in both, and only the acted workspace's link places are named again.
@MainActor @Suite(.serialized)
struct TitleReadsWakesDoNotGrowWithSessionTests {
    static let small = 200
    static let large = 1_200

    enum Step: String, CaseIterable, Sendable {
        case front = "a Mac tab shows a Cloud chat in place"
        case unfront = "the Mac tab shows its own page again"
    }

    /// One measured window per size, for the whole suite.
    private static var measured: [Int: [Step: ActionWakesCount]] = [:]

    static func counts(others: Int) async throws -> [Step: ActionWakesCount] {
        if let counts = measured[others] { return counts }
        let counts = try await ActionWakesSession.open(others: others) { session in
            // The acted workspace's agent chat, fronted as a Cloud start in place fronts its New Tab page.
            let chat = try session.tab(ActionWakesSession.surface(1, 3))
            let services = session.services, fronts = services.agentTabs.frontedChats
            let mac = AgentTabKey(machine: services.daemon.machineID, key: chat.id)
            var counts: [Step: ActionWakesCount] = [:]
            counts[.front] = try await session.measure {
                fronts.front(mac, with: .init(machine: "cloud-title-test", key: "tab_cloud_title_test", workspace: "ws-cloud-title-test"))
            }
            try #require(fronts.front(ofTab: chat.id) { services.daemon.machineID } != nil, "fixture: the chat tab shows no Cloud chat")
            counts[.unfront] = try await session.measure { fronts.gone(mac) }
            try #require(fronts.isEmpty, "fixture: a front is left after the Mac tab's own page came back")
            return counts
        }
        measured[others] = counts
        for (step, count) in counts.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            for site in count.wakes.keys.sorted() { print("TitleReadsWakes \(others) \(step.rawValue): wakes \(site): \(count.wakes[site] ?? 0)") }
        }
        return counts
    }

    private static func pair(_ step: Step) async throws -> (small: ActionWakesCount, large: ActionWakesCount) {
        let small = try #require(try await counts(others: small)[step], "fixture: the small session did not run \(step.rawValue)")
        let large = try #require(try await counts(others: large)[step], "fixture: the large session did not run \(step.rawValue)")
        return (small, large)
    }

    @Test(.timeLimit(.minutes(10)), arguments: Step.allCases)
    func aFrontWakesAsManyObserversInALargeSessionAsInASmallOne(_ step: Step) async throws {
        let (small, large) = try await Self.pair(step)
        #expect(large.total == small.total,
                "\(step.rawValue) woke \(small.total) observers with \(Self.small) other workspaces and \(large.total) with \(Self.large); grew: \(ActionWakesDoNotGrowWithSessionTests.grew(small, large))")
    }

    /// The link places of the acted workspace are the only ones a front stales (and names again on a page's next push).
    @Test(.timeLimit(.minutes(10)), arguments: Step.allCases)
    func aFrontStalesTheLinkPlacesOfTheActedWorkspaceOnly(_ step: Step) async throws {
        let (small, large) = try await Self.pair(step)
        for (others, count) in [(Self.small, small), (Self.large, large)] {
            let places = count.wakes.filter { $0.key.hasPrefix("CmuxNextAgentPane/AgentPaneLinkPlaces.swift") }.values.reduce(0, +)
            #expect(places <= 1, "\(step.rawValue) with \(others) other workspaces staled the link places of \(places) workspaces (bound 1)")
            #expect(count.titleBuilds <= 1, "\(step.rawValue) with \(others) other workspaces built the chat titles of \(count.titleBuilds) workspaces again (bound 1); a far workspace's title read changed: \(count.farTitleReads)")
        }
    }
}
