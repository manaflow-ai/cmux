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
/// iOS 26.5). The terminal's bottom soft edge still follows the dock, through the key row and the Jump
/// to bottom row above the composer; no container sits on the composer or on a view that holds it.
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
        #expect(!containers.isEmpty, "the bottom soft edge still has elements (the key row, the Jump row)")
        for container in containers {
            #expect(!host.isDescendant(of: container),
                    "\(NSStringFromClass(type(of: container))) holds the composer: its glass takes the edge's glass style")
        }
    }
}
#endif
