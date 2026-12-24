#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A row's icon and pin sit where the cell's `HStack` (`WorkspaceRow.name`, centre alignment) puts them beside the name:
/// centred on its line. The Metal list set them on the name's baseline, which put the sparkles symbol 2 px high on a 3x
/// screen (the n5000 fling's pixel check at f56475fc: 24 frames whose sparkle sat 16.5 px from its line, the UIKit
/// list's 15.5).
@MainActor
@Suite(.serialized) struct WorkspacesMetalIconPlacementTests {
    private final class Frames {
        var image = CGRect.zero
        var text = CGRect.zero
    }

    /// The cell's line 1 measured as SwiftUI lays it out on a 3x screen: the image's and the name's frames.
    private static func swiftUI(_ symbol: String, imageFont: Font) -> (image: CGRect, text: CGRect) {
        let frames = Frames()
        let view = HStack(spacing: 5) {
            Image(systemName: symbol).font(imageFont)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("line")) } action: { frames.image = $0 }
            Text("Name").font(.body.weight(.semibold))
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("line")) } action: { frames.text = $0 }
        }
        .coordinateSpace(.named("line"))
        .fixedSize()
        .environment(\.dynamicTypeSize, .large)
        let host = UIHostingController(rootView: view)
        host.traitOverrides.displayScale = 3
        host.traitOverrides.preferredContentSizeCategory = .large
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 200))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        window.isHidden = true
        return (frames.image, frames.text)
    }

    /// The Metal row's line 1: the tagged image's frame and the name's text box.
    private static func metal(icon: String?, pinned: Bool, tag: ListTag) throws -> (image: CGRect, text: CGRect) {
        var ws = Workspace(id: "a", macID: "mac-1", title: "Name", directory: "~/a", branch: "main", tabs: [],
                           lastActivityAt: WorkspacesMetalPresenterTests.now.addingTimeInterval(-360))
        ws.icon = icon
        if pinned { ws.group = MacWorkspaceGroup(id: "g", name: "G"); ws.isPinnedInGroup = true }
        let model = WorkspaceRowModel(workspace: ws, status: .idle, isStale: false, tracksMacData: false, canManage: true,
                                      canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false)
        let content = WorkspacesMetalSnapshotBuilder.rowContent(model, spacing: 0, now: WorkspacesMetalPresenterTests.now)
        let context = ListLayoutContext(width: 402, scale: 3,
                                        appearance: ListAppearance(contentSizeCategory: UIContentSizeCategory.large.rawValue),
                                        fonts: ListFontRegistry())
        let display = ListLayoutEngine.layout(ListRow(id: "ws.a", content: content), presenter: WorkspacesMetalPresenter(),
                                              context: context)
        let image = try #require(display.items.first { $0.tag == tag }?.frame)
        let text = try #require(display.textFrames["title"])
        return (image, text)
    }

    @Test(arguments: ["sparkles", "terminal", "hammer", "globe", "doc.text", "server.rack", "leaf", "book"])
    func anIconSitsWhereTheCellsHStackPutsIt(symbol: String) throws {
        let swiftUI = Self.swiftUI(symbol, imageFont: .body)
        let metal = try Self.metal(icon: symbol, pinned: false, tag: "icon")
        #expect(abs(metal.image.height - swiftUI.image.height) < 0.5, "\(symbol) height")
        let want = swiftUI.image.minY - swiftUI.text.minY
        let got = metal.image.minY - metal.text.minY
        #expect(abs(got - want) < 0.34, "\(symbol): \(got) from the name's top, the cell's \(want)")
    }

    @Test func thePinSitsWhereTheCellsHStackPutsIt() throws {
        let swiftUI = Self.swiftUI(WorkspaceRow.pinInGroupSymbol, imageFont: .footnote)
        let metal = try Self.metal(icon: nil, pinned: true, tag: "pin")
        let want = swiftUI.image.minY - swiftUI.text.minY
        let got = metal.image.minY - metal.text.minY
        #expect(abs(got - want) < 0.34, "pin: \(got) from the name's top, the cell's \(want)")
    }
}
#endif
