#if os(iOS)
import CmuxMobileArtifacts
import Foundation
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// Aziz, 2026-12-05: "the border is still drawn around the composer bar edges when the text is long
/// enough". Glass inside a scroll edge element container (`UIScrollEdgeElementContainerInteraction`)
/// takes the edge's own glass style, and on iOS 26 that style turns a field taller than about 70 pt
/// into a lighter material with a bright rim on every side (ComposerTallRimUITests reads the pixels on
/// iOS 26.5). On iOS 26 the terminal's bottom soft edge follows the dock through a shelf behind it
/// (`BottomEdgeShelf`): one container, shown, over the whole dock, and never holding the composer. iOS
/// 27 draws that glass regular in a container too, and there the dock is the container, as before the
/// shelf (`BottomEdgeShelf.isNeeded`).
@MainActor
@Suite(.serialized) struct TerminalComposerScrollEdgeTests {
    @MainActor
    final class Silent: TerminalSession {
        let programName = "zsh"
        let isAlternateScreen = false
        var connectionState: TerminalConnectionState = .connecting(mac: "Mac Studio")
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) {}
        func stop() {}
    }

    @Test func theBottomEdgeLeavesTheComposerGlassOut() throws {
        guard #available(iOS 26.0, *) else { return }
        let model = TerminalModel(session: Silent(), artifactSource: UnavailableArtifactSource(), title: "edge")
        let screen = TerminalViewController(model: model)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.isHidden = false
        defer { window.isHidden = true }
        screen.view.layoutIfNeeded()

        var composer: UIView?
        var containers: [UIView] = []
        func walk(_ view: UIView) {
            // The composer's hosting view (`_UIHostingView<TerminalComposer>`).
            if composer == nil, String(describing: type(of: view)).contains("<TerminalComposer>") { composer = view }
            let bottom = view.interactions.contains { interaction in
                guard let edge = interaction as? UIScrollEdgeElementContainerInteraction else { return false }
                return edge.edge == .bottom && edge.scrollView != nil
            }
            if bottom { containers.append(view) }
            view.subviews.forEach(walk)
        }
        walk(window)
        let host = try #require(composer, "the composer's hosting view is in the window")
        let names = containers.map { NSStringFromClass(type(of: $0)) }
        if #available(iOS 27.0, *) {
            // The dock: the stack holding the composer whose rect is the dock's, as before the shelf.
            #expect(containers.count == 1, "one bottom edge container, the dock: \(names)")
            let dock = try #require(containers.first)
            #expect(host.isDescendant(of: dock), "the dock holds the composer: \(names)")
            #expect(dock !== screen.view && dock !== window, "the container is the dock, not the page")
            let edge = dock.interactions.compactMap { $0 as? UIScrollEdgeElementContainerInteraction }.first
            #expect(edge?.scrollView != nil && edge?.edge == .bottom)
            return
        }
        #expect(containers.count == 1, "one bottom edge container, the dock's shelf: \(names)")
        let shelf = try #require(containers.first)
        #expect(names.first?.hasSuffix(".BottomEdgeShelf") == true, "\(names)")
        #expect(!host.isDescendant(of: shelf), "the shelf holds the composer: its glass takes the edge's glass style")
        #expect(!shelf.isHidden && shelf.alpha == 1)
        #expect(shelf.subviews.contains { !$0.isHidden && $0.frame.height > 0 }, "the shelf holds an element")
        let covered = shelf.convert(shelf.bounds, to: window)
        let card = host.convert(host.bounds, to: window)
        #expect(covered.insetBy(dx: -0.5, dy: -0.5).contains(card), "the shelf \(covered) covers the composer \(card)")
    }
}
#endif
