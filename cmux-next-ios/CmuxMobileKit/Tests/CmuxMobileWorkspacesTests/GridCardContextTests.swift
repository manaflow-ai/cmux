#if os(iOS)
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces
@testable import CmuxTabsKit

/// A grid card's actions run on the grid's values as of its last run (`GridCardLive`,
/// `GridCardContext`): a card that was not run again after the grid changed still taps, selects,
/// drags and closes as the grid is now.
@MainActor @Suite struct GridCardContextTests {
    final class Calls {
        var selected: [String] = []
        var queued: [String] = []
        var closed: [String] = []
        var selection = TabSelection()
        var dragging: String?
        var selecting = false
    }

    private func context(_ source: ClosedPageFreedTests.PageSource, _ calls: Calls, selecting: Bool,
                         interactive: Bool, swipes: CardSwipeState) -> GridCardContext<ClosedPageFreedTests.PageSource> {
        GridCardContext(
            source: source, swipes: swipes, chrome: TabZoomDriver(),
            layout: OverviewLayout(size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34, count: 1),
            theme: TabsKitTheme(), selecting: selecting, gridInteractive: interactive, swipeInteractive: true,
            hiddenTabId: nil,
            selection: Binding(get: { calls.selection }, set: { calls.selection = $0 }),
            dragging: Binding(get: { calls.dragging }, set: { calls.dragging = $0 }),
            selectingMode: Binding(get: { calls.selecting }, set: { calls.selecting = $0 }),
            onSelect: { calls.selected.append($0) },
            onClose: { calls.closed.append($0); return true },
            onQueueSelect: { calls.queued.append($0) })
    }

    /// The grid arrives (taps were queued, now they open), then Select Tabs turns on: the same
    /// box answers each tap as the grid is at that moment.
    @Test func aTapActsOnTheGridAsItIsNow() {
        let source = ClosedPageFreedTests.PageSource(), calls = Calls(), swipes = CardSwipeState()
        let live = GridCardLive<ClosedPageFreedTests.PageSource>()
        live.context = context(source, calls, selecting: false, interactive: false, swipes: swipes)
        live.context?.cardTapped("t")
        #expect(calls.queued == ["t"] && calls.selected.isEmpty)
        live.context = context(source, calls, selecting: false, interactive: true, swipes: swipes)
        live.context?.cardTapped("t")
        #expect(calls.selected == ["t"])
        live.context = context(source, calls, selecting: true, interactive: true, swipes: swipes)
        live.context?.cardTapped("t")
        #expect(calls.selection.contains("t") && calls.selected == ["t"])
    }

    /// A drag, the menu's Select Tabs and Close Tab write to the grid's state and the screen.
    @Test func dragSelectAndCloseReachTheGrid() async {
        let source = ClosedPageFreedTests.PageSource(), calls = Calls(), swipes = CardSwipeState()
        let live = GridCardLive<ClosedPageFreedTests.PageSource>()
        live.context = context(source, calls, selecting: false, interactive: true, swipes: swipes)
        live.context?.setDragging("t")
        #expect(calls.dragging == "t")
        live.context?.setDragging(nil)
        #expect(calls.dragging == nil)
        live.context?.beginSelecting("t")
        #expect(calls.selecting && calls.selection.contains("t"))
        let closed = await live.context?.closeTapped("t")
        #expect(closed == true && calls.closed == ["t"])
        // Select Tabs on: the card's menu is empty.
        live.context = context(source, calls, selecting: true, interactive: true, swipes: swipes)
        #expect(live.context?.cardMenu(source.tabs[0]).isEmpty == true)
    }

    /// The box holds no copy of the grid: what it keeps goes with the context it is handed.
    @Test func theBoxKeepsOnlyItsContext() {
        let live = GridCardLive<ClosedPageFreedTests.PageSource>()
        weak var weakSource: ClosedPageFreedTests.PageSource?
        do {
            let source = ClosedPageFreedTests.PageSource()
            weakSource = source
            live.context = context(source, Calls(), selecting: false, interactive: true, swipes: CardSwipeState())
        }
        #expect(weakSource != nil)
        live.context = nil
        #expect(weakSource == nil)
    }

    // MARK: The lifted card

    static let page = CGSize(width: 402, height: 874)

    /// A tab whose card is a picture drawn at the page's size, as a chat's is: 40 pt of red at its
    /// left edge, 40 pt of blue at its right, and a green row 100 pt down, which `offset` 100 puts
    /// at the card's top.
    @Observable @MainActor final class PictureSource: TabsDataSource {
        var tabs = [TabsKitTab(id: "t", kind: .web, title: "T", address: .title("T"), features: [.pageMenu])]
        var activeTabID: TabsKitTab.ID? = "t"
        var newTabOptions = [TabsKitNewTabOption(id: "web", title: "New Tab", systemImage: "plus", kind: .web)]
        @ObservationIgnored var offset: CGFloat = 0

        func activate(_ id: TabsKitTab.ID) { activeTabID = id }
        func close(_ id: TabsKitTab.ID) async -> Bool { false }
        func createTab(_ option: TabsKitNewTabOption) async -> TabsKitTab.ID? { nil }
        func content(for tab: TabsKitTab, context: TabsKitContentContext) -> some View { Color.clear }
        func cardContentOffset(for id: TabsKitTab.ID, visibleHeight: CGFloat) -> CGFloat { offset }
        func card(for tab: TabsKitTab) -> some View {
            ZStack(alignment: .topLeading) {
                Color.white
                Color.green.frame(height: 40).offset(y: 100)
                Color.red.frame(width: 40)
                Color.blue.frame(width: 40).offset(x: GridCardContextTests.page.width - 40)
            }
            .frame(width: GridCardContextTests.page.width, height: GridCardContextTests.page.height)
        }
    }

    private enum Ink { case red, green, blue, white, other }

    static let card = CGRect(x: 0, y: 0, width: 177, height: 249)

    /// The preview of a card 177 x 249.
    private func preview(_ source: PictureSource) -> AnyView {
        let context = GridCardContext(
            source: source, swipes: CardSwipeState(), chrome: TabZoomDriver(),
            layout: OverviewLayout(size: Self.page, safeTop: 62, safeBottom: 34, count: 1),
            theme: TabsKitTheme(), selecting: false, gridInteractive: true, swipeInteractive: true, hiddenTabId: nil,
            selection: .constant(TabSelection()), dragging: .constant(nil), selectingMode: .constant(false),
            onSelect: { _ in }, onClose: { _ in false }, onQueueSelect: { _ in })
        return context.cardMenuPreview(source.tabs[0], card: Self.card, scale: 1)
    }

    /// The preview, drawn, and the color at `points`.
    private func lifted(_ source: PictureSource, at points: [CGPoint]) throws -> [Ink] {
        try inks(#require(TabsKitStill.image(preview(source), layout: Self.card.size, scale: 1)), at: points)
    }

    private func inks(_ image: UIImage, at points: [CGPoint]) throws -> [Ink] {
        let cg = try #require(image.cgImage)
        return try points.map { point in
            var pixel = [UInt8](repeating: 0, count: 4)
            let bitmap = try #require(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                space: CGColorSpaceCreateDeviceRGB(),
                                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            bitmap.draw(cg, in: CGRect(x: -point.x, y: point.y + 1 - CGFloat(cg.height),
                                       width: CGFloat(cg.width), height: CGFloat(cg.height)))
            let (r, g, b) = (pixel[0], pixel[1], pixel[2])
            if r > 200, g > 200, b > 200 { return .white }
            if r > 150, g < 130, b < 130 { return .red }
            if b > 150, r < 130 { return .blue }
            if g > 150, r < 130 { return .green }
            return .other
        }
    }

    /// Long press: the lifted card shows what the card showed, the whole width of the page scaled
    /// down. It was laid out at the card's own size, so a picture drawn at the page's size showed at
    /// full size, cut at both sides.
    @Test func theLiftedCardShowsThePageScaledDown() throws {
        let inks = try lifted(PictureSource(), at: [CGPoint(x: 8, y: 125), CGPoint(x: 88, y: 125), CGPoint(x: 169, y: 125)])
        #expect(inks == [.red, .white, .blue])
    }

    /// The page's offset on its card is in page points: the lifted card's first row is the card's.
    @Test func theLiftedCardKeepsTheCardsFirstRow() throws {
        let source = PictureSource()
        source.offset = 100
        let inks = try lifted(source, at: [CGPoint(x: 88, y: 8), CGPoint(x: 88, y: 25)])
        #expect(inks == [.green, .white])
    }

    /// UIKit puts the lifted card at its window's top, under the status bar, before it moves it onto
    /// the card. The safe area there pushed the card down inside its own shape, by half of the inset,
    /// so it lifted 31 pt below the card it came from.
    @Test func theLiftedCardIsNotPushedDownByTheStatusBar() async throws {
        let source = PictureSource()
        source.offset = 100
        let view = CardInteraction.liftedView(preview(source), size: Self.card.size)
        let controller = UIViewController()
        controller.additionalSafeAreaInsets.top = 62
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.page))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.addSubview(view)
        for _ in 0 ..< 10 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16)) // test: lets SwiftUI lay the hosted card out
        }
        #expect(view.safeAreaInsets.top >= 62, "the view is not under the status bar")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { view.layer.render(in: $0.cgContext) }
        #expect(try inks(image, at: [CGPoint(x: 88, y: 8), CGPoint(x: 88, y: 25)]) == [.green, .white])
    }
}
#endif
