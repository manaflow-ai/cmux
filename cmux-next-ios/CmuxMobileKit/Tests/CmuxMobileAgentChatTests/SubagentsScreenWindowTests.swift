#if os(iOS) && DEBUG
@testable import CmuxMobileAgentChat
@testable import CmuxMobileDesign
import Foundation
import SwiftUI
import Testing
import UIKit

/// MEM-CAP for the Subagents list (#72315 review, Med): only base symbols here, so this suite runs
/// red on base (graft it alone) and green on head.
@MainActor
@Suite(.serialized) struct SubagentsScreenWindowTests {
    static let at = Date(timeIntervalSince1970: 1_700_000_000)

    /// The screen itself: with 10,000 subagents the collection view lists a window, not every row.
    /// Red on base (#72315's `PagedList(items:)` listed all 10,000).
    @Test func theScreenListsAWindowNotEveryRow() async throws {
        let store = AgentChatStore(source: SubagentListsCoalesceTests.Silent())
        store.nextFrame = nil
        for index in 0..<10_000 {
            store.apply(.subagent(AgentSubagentChange(id: "a\(index)", name: "a\(index)", task: "task \(index)", state: .completed, at: Self.at)))
        }
        let host = UIHostingController(rootView: NavigationStack {
            SubagentsScreen(store: store, surface: AgentChatSurface())
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var list: UICollectionView?
        for _ in 0..<60 {
            await SubagentsListShiftTests.frame(window)
            list = SubagentsListShiftTests.collectionView(in: host.view)
            if let list, list.numberOfSections > 0, list.numberOfItems(inSection: 0) > 0 { break }
        }
        let rows = try #require(list, "the Subagents list draws a collection view")
        let count = rows.numberOfItems(inSection: 0)
        print("SUBAGENTS-SCREEN rows listed \(count) of 10000")
        // The window (120) plus the edge's row; base listed 10,000.
        #expect(count <= 121, "the list holds \(count) rows of 10,000")
    }
}
#endif
