#if os(iOS)
@testable import CmuxTabsKit
import Observation
import SwiftUI
import Testing
import UIKit

/// The tab grid drawn at the window sizes no fleet simulator has (iPhone Duo's displays, with the
/// Workspaces list shown and hidden, both ways up) beside an iPhone's and an iPad's: a card is the
/// area its tab shows in, scaled to the card's width (Aziz, 2026-12-22, on his iPhone Duo beside the
/// list: the cards were far too tall). Each grid is kept as a picture in the test's attachments,
/// its glass left out.
/// The numbers for every layout: CmuxTabsKit's `OverviewLayoutTests`.
@MainActor @Suite(.serialized) struct TabGridCardShapeTests {
    struct Layout: CustomTestStringConvertible, Sendable {
        var name: String
        var size: CGSize
        /// Safe-area insets: the status bar or a side strip, the list over the page, the tab bar.
        var insets: UIEdgeInsets
        var regular = true
        var testDescription: String { name }
    }

    nonisolated static let layouts = [
        Layout(name: "duo-inner-portrait-list", size: CGSize(width: 669, height: 951), insets: UIEdgeInsets(top: 28, left: 250, bottom: 83, right: 0)),
        Layout(name: "duo-inner-portrait", size: CGSize(width: 669, height: 951), insets: UIEdgeInsets(top: 28, left: 0, bottom: 83, right: 0)),
        Layout(name: "duo-inner-landscape-list", size: CGSize(width: 951, height: 669), insets: UIEdgeInsets(top: 0, left: 320, bottom: 20, right: 84)),
        Layout(name: "duo-inner-landscape", size: CGSize(width: 951, height: 669), insets: UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 84)),
        Layout(name: "duo-outer-portrait", size: CGSize(width: 466, height: 678), insets: UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 84), regular: false),
        Layout(name: "duo-outer-landscape", size: CGSize(width: 678, height: 466), insets: UIEdgeInsets(top: 28, left: 0, bottom: 20, right: 0), regular: false),
        Layout(name: "iphone-portrait", size: CGSize(width: 402, height: 874), insets: UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0), regular: false),
        Layout(name: "iphone-landscape", size: CGSize(width: 874, height: 402), insets: UIEdgeInsets(top: 0, left: 62, bottom: 21, right: 62), regular: false),
        Layout(name: "ipad-portrait-list", size: CGSize(width: 834, height: 1210), insets: UIEdgeInsets(top: 32, left: 320, bottom: 20, right: 0)),
        Layout(name: "ipad-landscape-list", size: CGSize(width: 1210, height: 834), insets: UIEdgeInsets(top: 32, left: 320, bottom: 20, right: 0)),
    ]

    /// What rests on the page's bottom bar: a terminal's key row and composer.
    static let dock: CGFloat = 100

    @Observable @MainActor final class Source: TabsDataSource {
        var tabs = (1 ... 6).map { TabsKitTab(id: "t\($0)", kind: .web, title: "Tab \($0)", address: .title("Tab \($0)"), features: [.pageMenu]) }
        var activeTabID: TabsKitTab.ID? = "t1"
        var newTabOptions = [TabsKitNewTabOption(id: "web", title: "New Tab", systemImage: "plus", kind: .web)]
        @ObservationIgnored var insets = EdgeInsets()
        @ObservationIgnored var page = CGSize.zero
        @ObservationIgnored var aspect: CGFloat?

        func activate(_ id: TabsKitTab.ID) { activeTabID = id }
        func close(_ id: TabsKitTab.ID) async -> Bool { false }
        func createTab(_ option: TabsKitNewTabOption) async -> TabsKitTab.ID? { nil }
        func cardBottomChrome(pageSize: CGSize, insets: EdgeInsets) -> CGFloat { insets.bottom + TabGridCardShapeTests.dock }
        func content(for tab: TabsKitTab, context: TabsKitContentContext) -> some View {
            insets = context.safeAreaInsets
            page = context.pageSize
            return Ruled(insets: context.safeAreaInsets)
        }
        func card(for tab: TabsKitTab) -> some View { CardProbe(source: self) }
    }

    /// A page: rows between its bars, the bars' bands dark.
    struct Ruled: View {
        var insets: EdgeInsets
        var body: some View {
            GeometryReader { geo in
                let bottom = insets.bottom + TabGridCardShapeTests.dock
                let rows = max(1, Int((geo.size.height - insets.top - bottom) / 24))
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(1 ... rows, id: \.self) { row in
                        Text("\(row) of \(rows)  the quick brown fox jumps over the lazy dog").lineLimit(1)
                            .font(.system(size: 15, design: .monospaced)).foregroundStyle(row == 1 || row == rows ? .green : .white)
                            .frame(height: 24)
                    }
                }
                .padding(.leading, insets.leading + 6)
                .padding(.top, insets.top)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            }
            .background(Color(white: 0.16))
            .overlay(alignment: .top) { Color.red.opacity(0.55).frame(height: insets.top) }
            .overlay(alignment: .bottom) { Color.red.opacity(0.55).frame(height: insets.bottom + TabGridCardShapeTests.dock) }
        }
    }

    /// A card draws the page, and says how far down it the card shows.
    struct CardProbe: View {
        let source: Source
        @Environment(\.tabsKitCardAspect) private var aspect
        var body: some View {
            Ruled(insets: source.insets).onChange(of: aspect, initial: true) { _, new in source.aspect = new }
        }
    }

    @Test(arguments: layouts)
    func aCardShowsThePageBetweenItsBars(_ l: Layout) async throws {
        let source = Source()
        let window = UIWindow(frame: CGRect(origin: .zero, size: l.size))
        let host = UIHostingController(rootView: TabsView(source: source, isShowingOverview: .constant(true)))
        window.rootViewController = host
        window.traitOverrides.horizontalSizeClass = l.regular ? .regular : .compact
        window.traitOverrides.verticalSizeClass = l.regular || l.size.height > l.size.width ? .regular : .compact
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let own = window.safeAreaInsets
        host.additionalSafeAreaInsets = UIEdgeInsets(top: l.insets.top - own.top, left: l.insets.left - own.left,
                                                     bottom: l.insets.bottom - own.bottom, right: l.insets.right - own.right)
        for _ in 0 ..< 90 {
            host.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
        }
        // `drawHierarchy` draws nothing in the package's test host; the layers do draw, without glass.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let shot = UIGraphicsImageRenderer(size: l.size, format: format).pngData { context in
            UIColor.black.setFill()
            context.fill(window.bounds)
            window.traitCollection.performAsCurrent { window.layer.render(in: context.cgContext) }
        }
        Attachment.record(shot, named: "tab-card-shape-\(l.name).png")
        let aspect = try #require(source.aspect)
        try #require(source.page == l.size, "the page is \(source.page)")
        // The card ends where the page's rows do, above the dock.
        let end = l.size.height - source.insets.bottom - Self.dock
        print("TABCARDSHAPE \(l.name) insets=\(source.insets) end=\(end) shown=\(aspect * l.size.width)")
        #expect(abs(aspect * l.size.width - end) < 1, "\(l.name): the card ends at \(aspect * l.size.width), its page's content at \(end)")
    }
}
#endif
