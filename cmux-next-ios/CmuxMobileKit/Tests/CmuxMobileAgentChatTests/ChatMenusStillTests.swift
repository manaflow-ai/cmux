#if os(iOS) && DEBUG
import CmuxMobileSupport
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Aziz, 2026-12-18: menus make him "chase" their options. The chat's bar (its title menu and More)
/// was declared by a view that read the turns, so every streamed token re-hosted the bar and
/// rebuilt both menus; the composer's model pill was built inline in a composer that re-runs at
/// each turn's start and end. A menu rebuilt while it is open re-lays out under the finger and
/// drops the tap. They are built again now only when what they show changes.
@MainActor @Suite(.serialized) struct ChatMenusStillTests {
    @MainActor @Observable final class Draft {
        var text = ""
        var attachments: [AgentAttachment] = []
        var focused = true
    }

    private func frames(_ host: UIViewController, _ count: Int) {
        for _ in 0 ..< count {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            host.view.layoutIfNeeded()
        }
    }

    private func show(_ view: some View) -> (UIHostingController<AnyView>, UIWindow) {
        let host = UIHostingController(rootView: AnyView(view))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        frames(host, 10)
        return (host, window)
    }

    /// A running chat with models and modes to pick (the pill shows).
    private func runningStore() -> AgentChatStore {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.modelsAvailable([ACPModelInfo(id: "opus", name: "Opus"), ACPModelInfo(id: "sonnet", name: "Sonnet")], current: "opus"))
        store.apply(.modesAvailable([ACPMode(id: "default", name: "Default"), ACPMode(id: "plan", name: "Plan")], current: "default"))
        store.apply(.batch(SmoothChatTests.turn(0, finished: false)))
        return store
    }

    @Test func streamedTokensDoNotRebuildTheBarsMenus() throws {
        let store = runningStore()
        let (host, window) = show(NavigationStack { AgentChatScreen(store: store) })
        defer { window.isHidden = true }
        frames(host, 20)
        let (title, more) = (MenuBuildProbe.count("chat.title"), MenuBuildProbe.count("chat.more"))
        try #require(title > 0 && more > 0, "the chat's bar never built its menus")
        for tick in 1 ... 20 {
            store.apply(.update(.agentMessageChunk(text: "token \(tick) ", messageId: "m0")))
            frames(host, 1)
        }
        frames(host, 10)
        #expect(MenuBuildProbe.count("chat.title") == title,
                "the title menu was built \(MenuBuildProbe.count("chat.title") - title) more times over 20 streamed tokens")
        #expect(MenuBuildProbe.count("chat.more") == more,
                "More was built \(MenuBuildProbe.count("chat.more") - more) more times over 20 streamed tokens")
    }

    /// What the bar shows still updates it: a mode switch moves the title menu's Mode check.
    @Test func aModeSwitchRebuildsTheTitleMenu() throws {
        let store = runningStore()
        let (host, window) = show(NavigationStack { AgentChatScreen(store: store) })
        defer { window.isHidden = true }
        frames(host, 20)
        let title = MenuBuildProbe.count("chat.title")
        try #require(title > 0, "the chat's bar never built its title menu")
        store.apply(.update(.currentMode("plan")))
        frames(host, 10)
        #expect(MenuBuildProbe.count("chat.title") > title, "the mode switched and the title menu was not built again")
    }

    @Test func turnsStartingAndEndingDoNotRebuildTheModelPill() throws {
        let store = runningStore()
        let draft = Draft()
        let composer = ChatComposer(
            store: store,
            text: Binding(get: { draft.text }, set: { draft.text = $0 }),
            attachments: Binding(get: { draft.attachments }, set: { draft.attachments = $0 }),
            focus: Binding(get: { draft.focused }, set: { draft.focused = $0 }),
            collapsible: false)
        let (host, window) = show(composer)
        defer { window.isHidden = true }
        let built = MenuBuildProbe.count("chat.picker")
        try #require(built > 0, "the composer never built its model pill")
        // Ten turns ending and the next starting: the chat's status and running state flip each time.
        for n in 0 ..< 10 {
            store.apply(.turnResult(turnId: "t\(n)", status: .completed, errorText: nil, at: SmoothChatTests.at))
            frames(host, 2)
            store.apply(.batch(SmoothChatTests.turn(n + 1, finished: false)))
            frames(host, 2)
        }
        frames(host, 10)
        // Typing redraws the composer too.
        for letter in "keep going" {
            draft.text.append(letter)
            frames(host, 1)
        }
        // At most once: the first turn or letter can settle a state the composer reads once (it
        // was once per turn and letter before, 30 times).
        #expect(MenuBuildProbe.count("chat.picker") <= built + 1,
                "the model pill's menu was built \(MenuBuildProbe.count("chat.picker") - built) more times over 10 turns and 10 letters")
    }

    /// A model switch still rebuilds the pill (its name and the check move).
    @Test func aModelSwitchRebuildsTheModelPill() throws {
        let store = runningStore()
        let draft = Draft()
        let composer = ChatComposer(
            store: store,
            text: Binding(get: { draft.text }, set: { draft.text = $0 }),
            attachments: Binding(get: { draft.attachments }, set: { draft.attachments = $0 }),
            focus: Binding(get: { draft.focused }, set: { draft.focused = $0 }),
            collapsible: false)
        let (host, window) = show(composer)
        defer { window.isHidden = true }
        let built = MenuBuildProbe.count("chat.picker")
        try #require(built > 0, "the composer never built its model pill")
        store.apply(.modelsAvailable([ACPModelInfo(id: "opus", name: "Opus"), ACPModelInfo(id: "sonnet", name: "Sonnet")], current: "sonnet"))
        frames(host, 10)
        #expect(MenuBuildProbe.count("chat.picker") > built, "the model switched and the pill was not built again")
    }
}
#endif
