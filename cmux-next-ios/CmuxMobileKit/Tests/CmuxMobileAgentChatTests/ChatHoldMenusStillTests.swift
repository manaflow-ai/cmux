#if os(iOS) && DEBUG
import CmuxMobileSupport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Aziz, 2026-12-18: menus make him "chase" their options. A finished turn's menus in the SwiftUI
/// transcript rows (the person's bubble's hold menu, the answer row's More) read the chat's turns
/// for their Bookmark, Pin, Read Aloud and Edit and Resend rows; every token another turn streams
/// changes the turns, so an open menu was built again under the finger. The answer's More has the
/// same rows (`ChatPolishMenuButtons`, `PromptMenuButtons`); SwiftUI fills a `Menu`'s rows only when
/// UIKit presents it, which a kit test cannot reach, so the bubble's menu stands for both.
@MainActor @Suite(.serialized) struct ChatHoldMenusStillTests {
    private func frames(_ host: UIViewController, _ count: Int) {
        for _ in 0 ..< count {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            host.view.layoutIfNeeded()
        }
    }

    private static func all(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(all) }

    /// A finished turn's row on screen while a second turn streams.
    private func show(_ kind: (AgentTurn) -> ChatRow.Kind) throws -> (AgentChatStore, UIHostingController<AnyView>, UIWindow) {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch(SmoothChatTests.turn(0)))
        store.apply(.batch(SmoothChatTests.turn(1, finished: false)))
        let turn = try #require(store.turns.first { $0.id == "t0" })
        let context = ChatRowContext(store: store, surface: AgentChatSurface())
        let row = ChatRow(id: "t0", turnID: "t0", kind: kind(turn), gap: 0)
        let host = UIHostingController(rootView: AnyView(ChatRowView(row: row, context: context).padding(.top, 200)))
        // In the test host's scene when it has one: UIKit presents menus only from a window in a scene.
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = host
        window.makeKeyAndVisible()
        frames(host, 20)
        return (store, host, window)
    }

    /// Streams twenty tokens of the other turn and returns how many more times `probe` was built.
    private func stream(_ store: AgentChatStore, _ host: UIViewController, counting probe: String) -> Int {
        let before = MenuBuildProbe.count(probe)
        for tick in 1 ... 20 {
            store.apply(.update(.agentMessageChunk(text: "token \(tick) ", messageId: "m1")))
            frames(host, 1)
        }
        frames(host, 10)
        return MenuBuildProbe.count(probe) - before
    }

    /// Opens `interaction`'s menu as UIKit does on a press: its delegate's configuration, then the
    /// configuration's menu (what UIKit shows), kept while the menu is open.
    private func open(_ interaction: UIContextMenuInteraction, in holder: UIView) throws -> UIMenu {
        let delegate = try #require(interaction.delegate, "the menu has no delegate")
        // Where a press finds the menu: the first point over the view that makes one.
        let points = stride(from: holder.bounds.minY, to: holder.bounds.maxY, by: 8).flatMap { y in
            stride(from: holder.bounds.maxX - 4, to: holder.bounds.minX, by: -16).map { CGPoint(x: $0, y: y) }
        }
        let configuration = try #require(points.lazy.compactMap { delegate.contextMenuInteraction(interaction, configurationForMenuAtLocation: $0) }.first,
                                         "no press on the view made a menu")
        typealias Provider = @convention(block) ([UIMenuElement]) -> UIMenu?
        let block = try #require(configuration.value(forKey: "actionProvider") as AnyObject?, "the menu has no rows to build")
        let provider = unsafeBitCast(block, to: Provider.self)
        return try #require(provider([]), "the menu built no rows")
    }

    private static func interactions(in view: UIView) -> [(UIView, UIContextMenuInteraction)] {
        all(view).flatMap { holder in holder.interactions.compactMap { $0 as? UIContextMenuInteraction }.map { (holder, $0) } }
    }

    @Test func anotherTurnStreamingDoesNotRebuildAnOpenBubbleMenu() throws {
        let (store, host, window) = try show { .prompt(text: $0.prompt, attachments: [], at: SmoothChatTests.at, isLast: false) }
        defer { window.isHidden = true }
        // The bubble's hold menu, opened as a hold opens it.
        let found = Self.interactions(in: host.view)
        let (holder, interaction) = try #require(found.first, "the bubble has no hold menu")
        let menu = try open(interaction, in: holder)
        frames(host, 10)
        try #require(MenuBuildProbe.count("chat.bubble.menu") > 0,
                     "the open hold menu never built its rows (\(found.count) menus, \(menu.children.count) rows)")
        let extra = stream(store, host, counting: "chat.bubble.menu") + stream(store, host, counting: "chat.polish")
        #expect(extra == 0, "the open hold menu's rows were built \(extra) more times over 40 streamed tokens of another turn")
    }
}
#endif
