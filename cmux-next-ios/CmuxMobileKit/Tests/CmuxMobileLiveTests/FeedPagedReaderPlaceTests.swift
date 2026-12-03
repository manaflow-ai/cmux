#if os(iOS)
@testable import CmuxMobileFeed
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit

/// The Feed on PagedList keeps the row being read in place when a web body above it is measured, at the half-point
/// bar. This is the port's own test of ``FeedReaderPlaceTests/aWebBodyMeasuredKeepsTheRowBeingRead()``. That test
/// drives the old table, which fails it on base too: the row after the body moves 120 pt (0c1de320, fleet 0c8b9da8).
/// The old-table test retires with the table.
@MainActor @Suite(.serialized) struct FeedPagedReaderPlaceTests {
    struct Screen: View {
        let model: FeedPagedModel
        var body: some View {
            FeedEventsList(model: model) { EmptyView() } pill: { _ in EmptyView() }
        }
    }

    /// The Feed on PagedList in a window, with the old-table suite's events (``FeedReaderPlaceTests/items()``).
    @MainActor final class Host {
        let model: FeedPagedModel
        let window: UIWindow
        init() {
            model = FeedPagedModel(store: FeedStore(items: []))
            model.update(FeedReaderPlaceTests.items())
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.rootViewController = UIHostingController(rootView: Screen(model: model))
            window.makeKeyAndVisible()
        }
        func close() { window.isHidden = true }

        var list: UICollectionView? { FeedPagedScaleTests.collectionView(in: window) }
        /// Where row `id` is in the list: the section holding the Feed's rows (an edge or a header is its own).
        func indexPath(_ id: String) -> IndexPath? {
            guard let list, let index = model.rows.firstIndex(where: { $0.id == id }) else { return nil }
            let section = (0 ..< list.numberOfSections).first { list.numberOfItems(inSection: $0) == model.rows.count }
            return section.map { IndexPath(item: index, section: $0) }
        }
        func frame(_ id: String) -> CGRect? {
            guard let list, let path = indexPath(id) else { return nil }
            return list.layoutAttributesForItem(at: path)?.frame
        }
        /// The row's top under the reader's top edge, in points on screen.
        func top(_ id: String) -> CGFloat? {
            guard let list, let frame = frame(id) else { return nil }
            return frame.minY - list.contentOffset.y - list.adjustedContentInset.top
        }
        /// The row's top as drawn now (its cell's and the list's presentation layers), mid-animation too.
        func shownTop(_ id: String) -> CGFloat? {
            guard let list, let path = indexPath(id), let cell = list.cellForItem(at: path), !cell.isHidden else { return nil }
            let row = cell.layer.presentation()?.frame ?? cell.frame
            let origin = list.layer.presentation()?.bounds.minY ?? list.bounds.minY
            return row.minY - origin - list.adjustedContentInset.top
        }
        func next(_ id: String) -> String {
            let index = model.rows.firstIndex { $0.id == id }!
            return model.rows[model.rows.index(after: index)].id
        }
        /// The body height the model lays row `id` out with (its web height once measured).
        func bodyHeight(_ id: String) -> CGFloat {
            guard let row = model.rows.first(where: { $0.id == id }), model.width > 0 else { return 0 }
            return model.layout(for: row, width: model.width).body.fullHeight
        }

        /// Layout passes and run-loop turns until the row frames stop changing (at least `minimum`).
        func settle(_ minimum: Duration = .milliseconds(600), sample: () -> Void = {}) async {
            let start = ContinuousClock.now
            var quiet = 0
            var last: [CGRect] = []
            while (quiet < 4 || ContinuousClock.now - start < minimum), ContinuousClock.now - start < .seconds(10) {
                window.layoutIfNeeded()
                sample()
                try? await Task.sleep(for: .milliseconds(16))
                let frames = model.rows.prefix(12).compactMap { frame($0.id) }
                quiet = frames == last && !frames.isEmpty ? quiet + 1 : 0
                last = frames
            }
        }

        /// Row `id` with its top `above` points over the reader's top edge (cut by it), the list at rest.
        func place(_ id: String, above: CGFloat) async {
            guard let list, let path = indexPath(id) else { return }
            list.scrollToItem(at: path, at: .top, animated: false)
            await settle(.milliseconds(200))
            guard let frame = frame(id) else { return }
            list.contentOffset.y = frame.minY - list.adjustedContentInset.top + above
            await settle(.milliseconds(400))
        }

        /// Waits (bounded) until row `id`'s body height is the same for eight settles: its web view has drawn and
        /// reported its own height, so the test's measurement is the only one that follows.
        func settleWebBody(_ id: String) async {
            let start = ContinuousClock.now
            var stable = 0
            var last: CGFloat = -1
            while stable < 8, ContinuousClock.now - start < .seconds(10) {
                await settle(.milliseconds(50))
                let height = frame(id)?.height ?? -1
                stable = height == last && height > 0 ? stable + 1 : 0
                last = height
            }
        }
    }

    /// The row being read: the row cut by the top edge has its top above the screen, so the reader reads the next
    /// row when its top is on screen (PagedList's ``PagedListController/firstReadable()``), else the cut row.
    static func kept(_ host: Host, _ id: String) -> String {
        guard let list = host.list, let next = host.top(host.next(id)) else { return id }
        let visible = list.bounds.height - list.adjustedContentInset.top - list.adjustedContentInset.bottom
        return next < visible - 0.5 ? host.next(id) : id
    }

    /// A web body is measured `change` points off what the row was laid out with: the row grows or shrinks by it,
    /// and the row being read stays where it was on screen, through the change and after (half a point).
    static func check(_ host: Host, _ id: String, change: CGFloat, _ what: String,
                      sourceLocation: SourceLocation = #_sourceLocation) async {
        let keptID = kept(host, id)
        guard let before = host.top(keptID), let heightBefore = host.frame(id)?.height else {
            Issue.record("\(what): rows \(keptID) or \(id) are not in the list", sourceLocation: sourceLocation)
            return
        }
        let offsetBefore = host.list?.contentOffset.y ?? 0
        var worst: CGFloat = 0
        func sample() {
            for top in [host.top(keptID), host.shownTop(keptID)].compactMap({ $0 }) where abs(top - before) > abs(worst) {
                worst = top - before
            }
        }
        host.model.rowWebHeight(id, host.bodyHeight(id) + change)
        sample()
        await host.settle(sample: sample)
        let after = host.top(keptID) ?? .infinity
        let heightAfter = host.frame(id)?.height ?? 0
        let offsetAfter = host.list?.contentOffset.y ?? 0
        let detail = "row \(id), kept \(keptID) at \(before), height \(heightBefore) -> \(heightAfter), offset \(offsetBefore) -> \(offsetAfter)"
        #expect(abs((heightAfter - heightBefore) - change) <= 1, "\(what): the row did not take the measured height: \(detail)",
                sourceLocation: sourceLocation)
        #expect(abs(after - before) <= 0.5, "\(what): the row being read moved \(after - before) pt on screen: \(detail)",
                sourceLocation: sourceLocation)
        #expect(abs(worst) <= 0.5, "\(what): the row being read moved \(worst) pt on screen on the way: \(detail)",
                sourceLocation: sourceLocation)
    }

    /// The case the old table fails on base: the web body of the row cut by the top edge is measured 120 pt taller,
    /// then 90 pt shorter. The row being read below it does not move.
    @Test func aWebBodyMeasuredKeepsTheRowBeingRead() async {
        let host = Host()
        defer { host.close() }
        await host.settle()
        let math = FeedReaderPlaceTests.math
        await host.place(math, above: 20)
        await host.settleWebBody(math)
        await Self.check(host, math, change: 120, "the web body is measured taller")
        await Self.check(host, math, change: -90, "the web body is measured shorter")
    }

    /// The row being read is the one whose body is measured (its top on screen, the reader at its top): its top stays.
    @Test func aWebBodyMeasuredInTheRowBeingReadKeepsItsTop() async {
        let host = Host()
        defer { host.close() }
        await host.settle()
        let math = FeedReaderPlaceTests.math
        await host.place(math, above: -40)
        await host.settleWebBody(math)
        await Self.check(host, math, change: 120, "the web body of the row being read is measured taller")
    }
}
#endif
