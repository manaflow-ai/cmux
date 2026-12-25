#if os(iOS) && DEBUG
import CmuxMobileSupport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Aziz, 2026-12-18: menus make him "chase" their options. Two of the agent chat's pages declared
/// their menus in a body that reads what agents change while they work: the Files and Artifacts
/// sheet drew its rows and the open file's preview (its More) from the chat's turns, which change
/// with every streamed token; the Event Inspector declared its More in the list that redraws with
/// each record the Mac sends. Each such run built the menus again, the open one too.
@MainActor @Suite(.serialized) struct SessionPagesMenusStillTests {
    private func frames(_ host: UIViewController, _ count: Int) {
        for _ in 0 ..< count {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            host.view.layoutIfNeeded()
        }
    }

    /// The titles of the pages each navigation controller under `controller` holds, and their bar items.
    private static func pages(in controller: UIViewController) -> [String] {
        var found: [String] = []
        if let navigation = controller as? UINavigationController {
            found += navigation.viewControllers.map {
                "\($0.navigationItem.title ?? "untitled") [\(($0.navigationItem.rightBarButtonItems ?? []).count) items]"
            }
        }
        for child in controller.children { found += pages(in: child) }
        return found
    }

    private func show(_ view: some View) -> (UIHostingController<AnyView>, UIWindow) {
        let host = UIHostingController(rootView: AnyView(view))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        frames(host, 20)
        return (host, window)
    }

    @Test func streamedTokensDoNotRebuildTheArtifactsMenus() async throws {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        // A finished turn that edited a file and was sent a note (the sheet lists both; the note
        // opens from the chat's own bytes), and a turn streaming.
        let note = AgentAttachment(kind: .file, name: "notes.txt", data: Data("Ship it on Friday.".utf8))
        store.apply(.batch([.userMessage(text: "Read this", promptId: "p9", turnId: "t9", attachments: [note], at: SmoothChatTests.at),
                            .turnStarted(turnId: "t9", at: SmoothChatTests.at),
                            .turnResult(turnId: "t9", status: .completed, errorText: nil, at: SmoothChatTests.at)]))
        store.apply(.batch(SmoothChatTests.turn(0, edit: true)))
        store.apply(.batch(SmoothChatTests.turn(1, finished: false)))
        let surface = AgentChatSurface()
        let (host, window) = show(SessionArtifactsSheet(store: store, surface: surface))
        defer { window.isHidden = true; window.rootViewController = nil }
        let rows = MenuBuildProbe.count("artifacts.row")
        try #require(rows > 0, "no row of the sheet built its menu")
        // The file open in its preview (its More: Share or Save, Copy Path, Copy Contents).
        let listed = SessionArtifacts.collect(turns: store.turns, subagents: [], cwd: "~").artifacts
        let file = try #require(listed.first { $0.name == "notes.txt" }, "the note is not listed: \(listed.map(\.name))")
        surface.artifacts.path = [file]
        // The preview loads the file in a task: this test waits off the main actor's queue so it runs.
        for _ in 0 ..< 300 where MenuBuildProbe.count("artifacts.preview.more") == 0 {
            try await Task.sleep(for: .milliseconds(20))
            frames(host, 1)
        }
        frames(host, 20)
        let more = MenuBuildProbe.count("artifacts.preview.more")
        try #require(more > 0, "the preview's More was never built; pages: \(Self.pages(in: host)), path \(surface.artifacts.path.map(\.name))")
        for tick in 1 ... 20 {
            store.apply(.update(.agentMessageChunk(text: "token \(tick) ", messageId: "m1")))
            frames(host, 1)
        }
        frames(host, 10)
        #expect(MenuBuildProbe.count("artifacts.preview.more") == more,
                "the preview's More was built \(MenuBuildProbe.count("artifacts.preview.more") - more) more times over 20 streamed tokens")
    }

    @Test func recordsArrivingDoNotRebuildTheInspectorsMore() throws {
        let journal = AgentEventJournal()
        journal.nextFrame = nil
        for n in 0 ..< 20 { journal.record(EventInspectorCoalesceTests.record(n)) }
        let (host, window) = show(NavigationStack { EventInspectorScreen(journal: journal, sessionID: "s") })
        // Gone after the test: a list left on screen would count in the next suite's list bodies.
        defer { window.isHidden = true; window.rootViewController = nil }
        let built = MenuBuildProbe.count("inspector.more")
        try #require(built > 0, "the inspector's More was never built")
        // The Mac sends twenty more records, one a frame, while an agent works.
        for n in 20 ..< 40 {
            journal.record(EventInspectorCoalesceTests.record(n))
            frames(host, 1)
        }
        frames(host, 10)
        #expect(MenuBuildProbe.count("inspector.more") == built,
                "More was built \(MenuBuildProbe.count("inspector.more") - built) more times over 20 records")
    }
}
#endif
