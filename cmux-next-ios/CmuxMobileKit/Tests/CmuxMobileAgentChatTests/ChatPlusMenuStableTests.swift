#if os(iOS)
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// The chat composer's + menu (Photos, Camera, Files, commands) stays the same while the
/// card redraws around it. A menu rebuilt while it is open drops the finger's highlight, so its
/// rows could not be picked while the agent ran: each context usage update and each letter typed
/// redrew the card, menu included.
@MainActor @Suite(.serialized) struct ChatPlusMenuStableTests {
    /// The draft, observed as the chat screen's is: a letter typed redraws the composer.
    @MainActor @Observable final class Draft {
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
        // A running chat already shows its context ring; the updates measured are the ones after it.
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

    /// The card redraws with each letter typed; the menu stays as it is.
    @Test func typingDoesNotRebuildTheMenu() throws {
        let page = page()
        defer { page.window.isHidden = true }
        let built = page.builds
        try #require(built > 0, "the composer shows its + menu")
        for letter in "look at this diff please" {
            page.draft.text.append(letter)
            page.frames(1)
        }
        #expect(page.builds - built == 0,
                "the + menu was built \(page.builds - built) more times while 24 letters were typed")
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

    /// The mode is the picker's, not the + menu's: a mode switch (from the Mac, the agent or the
    /// picker) leaves the + menu as it is, open or not.
    @Test func aModeSwitchLeavesTheMenu() throws {
        let page = page()
        defer { page.window.isHidden = true }
        let built = page.builds
        try #require(built > 0, "the composer shows its + menu")
        page.store.apply(.update(.currentMode("plan")))
        page.frames(3)
        try #require(page.store.currentModeID == "plan", "the mode switch reached the store")
        #expect(page.builds - built == 0, "the mode switched and the + menu was built \(page.builds - built) more times")
    }
}
#endif
