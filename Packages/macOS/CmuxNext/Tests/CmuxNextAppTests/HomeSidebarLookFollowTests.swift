import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextHome
import Testing

/// The Home sidebar follows the sidebar's density and text size (`HomeSidebarView.followHeaderMetrics`): its filter
/// circle, search field and Unread chip take the sizes of the sidebar's row tokens. Those tokens are a memo
/// (`SidebarRowTokens.current`) whose own tracking of `sidebar.*` bumps the memo's signal inside the setting's
/// will-set, so one write of a sidebar look setting called the follow's `onChange` up to four times, and the follow
/// armed a tracking for every call. Counted on the build that died (plain `withObservationTracking`, re-armed from
/// `onChange`), four Home sidebars held 4, 4, 5, 15, 26, 41, 120, 347, 979, 1,032, 3,925, 7,113, 12,980, 23,585, 42,509,
/// 73,312, 95,327 and 214,570 trackings after 18 writes, and the process 770 MiB for 71; the bench app reached 9.3 GB
/// and died growing the registrar's dictionary.
///
/// Each Home sidebar keeps the trackings it armed at the start through 50 cycles of each sidebar look setting, counted
/// by ``CancellableTracking/Count`` (a plain tracking is not counted: the follow's own is, so the count is never 0).
@MainActor @Suite(.serialized)
struct HomeSidebarLookFollowTests {
    private static let writes: [(name: String, write: (inout SidebarSectionsPreferences) -> Void)] = [
        ("sidebar.textSize = large", { $0.textSize = .large }),
        ("sidebar.textSize = larger", { $0.textSize = .larger }),
        ("sidebar.textSize = default", { $0.textSize = .standard }),
        ("sidebar.density = expanded", { $0.density = .expanded }),
        ("sidebar.density = comfortable", { $0.density = .comfortable }),
        ("sidebar.density = compact", { $0.density = .compact }),
        ("sidebar.groupHeader.background = solid", { $0.groupHeaderBackground = .solid }),
        ("sidebar.groupHeader.background = card", { $0.groupHeaderBackground = .card }),
        ("sidebar.groupHeader.background = auto", { $0.groupHeaderBackground = .auto }),
    ]

    @Test func fiftyCyclesOfEachLookSettingKeepTheHomeSidebarsTrackings() async {
        let count = CancellableTracking.Count()
        await CancellableTracking.Count.$current.withValue(count) { await Self.cycle(counting: count) }
    }

    private static func cycle(counting count: CancellableTracking.Count) async {
        _ = NSApplication.shared
        let before = DesignSettings.shared.sidebarSections
        defer { DesignSettings.shared.sidebarSections = before }
        let homes = (0..<4).map { _ in HomeSidebarView(frame: NSRect(x: 0, y: 0, width: 320, height: 700)) }
        func write(_ index: Int) async {
            var next = DesignSettings.shared.sidebarSections
            writes[index % writes.count].write(&next)
            DesignSettings.shared.sidebarSections = next
            for _ in 0..<64 { await Task.yield() }
        }
        // One round first: the tokens' memos arm under the first view that reads them after a change.
        for index in 0..<writes.count { await write(index) }
        let armed = count.live
        #expect(armed >= homes.count, "each Home sidebar's follow is one counted registration")
        var perWrite: [Int] = []
        for index in 0..<50 * writes.count {
            await write(index)
            perWrite.append(count.live)
            // A doubling follow is past any bound within a few writes: stop while the run still can.
            if count.live > armed + 4096 { break }
        }
        let most = perWrite.max() ?? armed
        print("home sidebar look: \(homes.count) Home sidebars, \(armed) registrations after the first round; over \(perWrite.count) writes at most \(most), \(count.live) at the end; first writes \(Array(perWrite.prefix(18)))")
        #expect(most <= armed + homes.count, "registrations grew from \(armed) to \(most); per write: \(Array(perWrite.prefix(24)))")
    }
}
