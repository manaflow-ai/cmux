#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// The chat composer's + menu (Camera, Photos, Files, modes, commands) stays the same while the
/// card redraws around it. A menu rebuilt while it is open drops the finger's highlight, so its
/// rows could not be picked while the agent ran: each context usage update and each letter typed
/// redrew the card, menu included.
@MainActor @Suite(.serialized) struct ChatPlusMenuStableTests {
    final class Draft {
        var text = ""
        var attachments: [AgentAttachment] = []
        var focused = true
    }

    @MainActor struct Page {
        let store: AgentChatStore
        let draft: Draft
        let host: UIHostingController<AnyView>
        let window: UIWindow

        /// How many times this chat's + menu was built.
        var builds: Int { ChatPlusMenuProbe.builds[ObjectIdentifier(store), default: 0] }

        func frames(_ count: Int) {
            for _ in 0 ..< count {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                host.view.layoutIfNeeded()
            }
        }
    }

    private func page() -> Page {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch(SmoothChatTests.turn(0, finished: false)))
        let draft = Draft()
        let composer = ChatComposer(
            store: store,
            text: Binding(get: { draft.text }, set: { draft.text = $0 }),
            attachments: Binding(get: { draft.attachments }, set: { draft.attachments = $0 }),
            focus: Binding(get: { draft.focused }, set: { draft.focused = $0 }),
            collapsible: false)
        let host = UIHostingController(rootView: AnyView(composer))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        let page = Page(store: store, draft: draft, host: host, window: window)
        page.frames(5)
        return page
    }

    @Test func contextUsageWhileTheAgentRunsDoesNotRebuildTheMenu() throws {
        let page = page()
        defer { page.window.isHidden = true }
        // A running chat already shows its context ring: its first reading adds the ring to the
        // card's row once (iOS 27 builds the menu again then), which is not the churn measured here.
        page.store.apply(.update(.usage(used: 500, size: 200_000)))
        page.frames(3)
        let built = page.builds
        try #require(built > 0, "the composer shows its + menu")
        for tick in 1 ... 30 {
            page.store.apply(.update(.usage(used: 1_000 * tick, size: 200_000)))
            page.frames(1)
        }
        try #require(page.store.contextUsage?.used == 30_000, "the usage updates reached the store")
        #expect(page.builds - built == 0,
                "the + menu was built \(page.builds - built) more times over 30 context usage updates")
    }

    /// What the menu lists still updates it: the agent's commands arriving add its Commands row.
    @Test func newCommandsRebuildTheMenu() throws {
        let page = page()
        defer { page.window.isHidden = true }
        let built = page.builds
        try #require(built > 0, "the composer shows its + menu")
        page.store.apply(.update(.availableCommands([ACPAvailableCommand(name: "review", description: "Review the diff", hint: nil)])))
        page.frames(3)
        #expect(page.builds > built, "the agent's commands came and the menu was not built again")
    }

    /// A mode switch (from the Mac, the agent or the pill) moves the Plan Mode toggle and the
    /// Permission Mode check: the menu is built again.
    @Test func aModeSwitchRebuildsTheMenu() throws {
        let page = page()
        defer { page.window.isHidden = true }
        let built = page.builds
        try #require(built > 0, "the composer shows its + menu")
        page.store.apply(.update(.currentMode("plan")))
        page.frames(3)
        try #require(page.store.currentModeID == "plan", "the mode switch reached the store")
        #expect(page.builds > built, "the mode switched and the menu was not built again")
    }
}
#endif
