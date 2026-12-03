#if os(iOS) && DEBUG
@testable import CmuxMobileChief
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// Home's list header id (I9-4): the header is drawn and measured again only when its id changes,
/// so the id must change with everything the header draws, and a status change under the pinned
/// grid must still re-measure it.
@MainActor
@Suite(.serialized) struct HomeHeaderInputTests {
    static let tile = HomeHeaderInput.Tile(id: "c0", avatar: "C0", name: "Conversation 0", detail: nil, unread: false,
                                           working: false, bubble: nil, muted: false)
    static let base = HomeHeaderInput(tiles: [tile], searching: false, creatingChief: nil, offCard: nil, cloudStatus: nil,
                                      cloudAction: nil, changeError: nil, otherChiefs: false, isChanging: false,
                                      primaryName: "Chief")

    /// Each value the header draws, changed on its own, makes a new id.
    @Test func everyValueTheHeaderDrawsChangesItsID() {
        var changes: [(String, HomeHeaderInput)] = []
        func change(_ name: String, _ edit: (inout HomeHeaderInput) -> Void) {
            var input = Self.base
            edit(&input)
            changes.append((name, input))
        }
        change("tile id") { $0.tiles[0].id = "c1" }
        change("avatar") { $0.tiles[0].avatar = "X" }
        change("name") { $0.tiles[0].name = "Renamed" }
        change("detail") { $0.tiles[0].detail = "Mac Studio" }
        change("unread") { $0.tiles[0].unread = true }
        change("working") { $0.tiles[0].working = true }
        change("bubble") { $0.tiles[0].bubble = "Done." }
        change("muted") { $0.tiles[0].muted = true }
        change("another tile") { $0.tiles.append(Self.tile) }
        change("searching") { $0.searching = true }
        change("creating") { $0.creatingChief = "New Chief" }
        change("off card") { $0.offCard = .off }
        change("off card state") { $0.offCard = .turningOn }
        change("cloud status") { $0.cloudStatus = "Cloud is unavailable." }
        change("cloud action") { $0.cloudAction = .retry }
        change("turn on chief") { $0.cloudAction = .turnOn("agent_b") }
        change("change error") { $0.changeError = "Couldn't switch." }
        change("other chiefs") { $0.otherChiefs = true }
        change("changing") { $0.isChanging = true }
        change("primary name") { $0.primaryName = "Renamed Chief" }
        change("toast room") { $0.bannerHeight = 52 }
        for (name, input) in changes {
            #expect(AnyHashable(input) != AnyHashable(Self.base), "changing \(name) kept the header's id, so it would show late")
        }
        #expect(AnyHashable(Self.base) == AnyHashable(Self.base))
    }

    /// The Cloud action names its chief by id, so turning on another chief is a new id.
    @Test func theCloudActionKeepsWhichChiefItTurnsOn() {
        let a = CloudChief(id: "agent_a", displayName: "A", isDefault: true, mainConversation: "conv_a", rev: 1, brainPlace: nil)
        let b = CloudChief(id: "agent_b", displayName: "B", isDefault: false, mainConversation: "conv_b", rev: 1, brainPlace: nil)
        #expect(HomeHeaderInput.action(.turnOn(a)) != HomeHeaderInput.action(.turnOn(b)))
        #expect(HomeHeaderInput.action(.create) == .create)
        #expect(HomeHeaderInput.action(nil) == nil)
    }

    struct Row: Identifiable, Equatable { let id: Int }

    /// A list with Home's header id: window moves with the same input measure the header once; the
    /// Cloud status appearing under the grid measures it again, at its new height.
    @Test func aStatusChangeStillMeasuresTheHeaderAgain() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let root = UIViewController()
        window.rootViewController = root
        let controller = PagedListController<Row, Text>(direction: .down, row: { Text("Row \($0.id)") },
                                                        edgeView: { _, _ in AnyView(EmptyView()) })
        controller.animatesNewest = false
        var input = Self.base
        func setHeader() {
            let shown = input
            // The grid, then the status card when there is a status, as Home's header draws them.
            controller.listHeader = {
                AnyView(VStack(spacing: 0) {
                    Color.gray.frame(height: 120)
                    if let status = shown.cloudStatus { Text(status).frame(height: 60) }
                })
            }
            controller.listHeaderID = AnyHashable(shown)
        }
        func show(_ rows: Range<Int>) {
            controller.redrawChrome()
            controller.update(items: rows.map { Row(id: $0) }, edge: .end)
            for _ in 0 ..< 6 {
                controller.collectionView.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        func headerHeight() -> CGFloat {
            let list = controller.collectionView
            list.layoutIfNeeded()
            let headers = list.subviews.filter { !($0 is UICollectionViewCell) && $0.frame.minY < 1 && $0.frame.height > 100 }
            return headers.map(\.frame.height).max() ?? 0
        }
        controller.collectionView.frame = CGRect(x: 0, y: 0, width: 402, height: 600)
        root.view.addSubview(controller.collectionView)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        setHeader()
        show(0 ..< 150)
        let first = controller.chromeMeasures
        try #require(first >= 1, "the header was never measured")
        for move in 1 ... 5 {
            setHeader()
            show(move * 5 ..< 150 + move * 5)
        }
        #expect(controller.chromeMeasures == first, "the same header input measured again over window moves")

        let before = headerHeight()
        input.cloudStatus = "Cloud is unavailable."
        setHeader()
        show(25 ..< 175)
        #expect(controller.chromeMeasures > first, "the Cloud status appeared and the header was not measured again")
        let after = headerHeight()
        #expect(before == 0 || after == 0 || after > before, "the header kept its old height (\(before) -> \(after))")
    }
}
#endif
