#if os(iOS)
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileWorkspaces
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileShell

/// The grid's reads of the Mac's screen as text (`read-screen`). Before: every terminal's card
/// asked when it was prepared and again when the grid opened, all at once, a tab with a kept
/// frame too (its frame was then replaced by the text), and a tab the Mac parked as well, which
/// started its shell. Now only a card with no frame asks, never a parked tab, one read at a time.
@MainActor @Suite(.serialized) struct TerminalCardScreenReadsTests {
    static let account = "acct-reads"

    /// The reads the content sent, held until `answer` lets each go.
    @MainActor final class Mac {
        var asked: [String] = []
        var out = 0
        var mostOut = 0
        private var waiting: [CheckedContinuation<String?, Never>] = []

        func read(_ tab: WorkspaceTab) async -> String? {
            asked.append(tab.id)
            out += 1
            mostOut = max(mostOut, out)
            let text = await withCheckedContinuation { waiting.append($0) }
            out -= 1
            return text
        }

        /// Answers the oldest read still out; false when none is.
        func answer(_ text: String? = "$ ls\nREADME.md") -> Bool {
            guard !waiting.isEmpty else { return false }
            waiting.removeFirst().resume(returning: text)
            return true
        }
    }

    static func jpeg() throws -> Data {
        // A still of a 390 pt page: two pixels a point, as the page's own stills are.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let image = UIGraphicsImageRenderer(size: CGSize(width: 390, height: 600), format: format).image { context in
            UIColor.darkGray.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 390, height: 600))
        }
        return try #require(image.jpegData(compressionQuality: 0.7))
    }

    /// One workspace of terminals: `framed` have a frame kept from an earlier launch, `parked`
    /// are parked on the Mac, the rest have nothing.
    static func setUp(count: Int, framed: Set<Int> = [], parked: Set<Int> = []) throws -> (GhosttyTerminalTabContent, Workspace, Mac) {
        let content = GhosttyTerminalTabContent()
        let store = TerminalFrameStore(directory: FileManager.default.temporaryDirectory
            .appending(path: "terminal-reads-\(UUID().uuidString)"))
        content.frameStore = store
        content.pageWidth = 390
        content.accountUserIDProvider = { Self.account }
        content.sessionProvider = { _, _ in nil }
        content.hasLiveSession = { _, _ in false }
        let mac = Mac()
        content.screenTextProvider = { [mac] tab, _ in await mac.read(tab) }
        var workspace = try #require(AppStore.mock().workspaces.first { !$0.macID.isEmpty })
        workspace.tabs = (0..<count).map { index in
            var tab = WorkspaceTab(id: "term-\(index)", kind: .terminal, title: "zsh \(index)")
            if parked.contains(index) { tab.startsOnShow = true }
            return tab
        }
        for index in framed {
            store.save(try jpeg(), for: TerminalFrameKey(accountID: account, macID: workspace.macID, surfaceID: "term-\(index)"),
                       stamp: content.frameStamp(macID: workspace.macID))
        }
        return (content, workspace, mac)
    }

    /// Lets the main actor's queued tasks run.
    static func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    /// Answers every read as it comes, until none is out.
    static func drain(_ mac: Mac) async {
        await settle()
        while mac.answer() { await settle() }
    }

    @Test func tenTerminalsAreReadOneAtATime() async throws {
        let (content, workspace, mac) = try Self.setUp(count: 10)
        defer { content.reset() }
        for tab in workspace.tabs { content.prepareCard(for: tab, in: workspace) }
        await Self.settle()
        // The workspace's list arrived: one read is out, not ten.
        #expect(mac.asked == ["term-0"])
        await Self.drain(mac)
        #expect(mac.asked == workspace.tabs.map(\.id))
        #expect(mac.mostOut == 1)
        #expect(content.screenReadsOutAtOnce == 1)
        #expect(content.model(forTabID: "term-9")?.cardScreenText == "$ ls\nREADME.md")
    }

    @Test func aTabWithAKeptFrameIsNeverRead() async throws {
        let (content, workspace, mac) = try Self.setUp(count: 6, framed: [0, 2, 3, 5])
        defer { content.reset() }
        for tab in workspace.tabs { content.prepareCard(for: tab, in: workspace) }
        await Self.drain(mac)
        #expect(mac.asked == ["term-1", "term-4"])
        // The grid opens: the framed tabs still ask nothing, and their frame is their card.
        content.overviewWillAppear(inactive: Array(workspace.tabs.dropFirst()))
        await Self.drain(mac)
        #expect(!mac.asked.contains("term-2") && !mac.asked.contains("term-3") && !mac.asked.contains("term-5"))
        let framed = try #require(content.model(forTabID: "term-2"))
        #expect(framed.snapshot != nil && framed.cardScreenText == nil)
        #expect(TerminalCardContent.choose(sessionStarted: false, connecting: false, hasSnapshot: framed.snapshot != nil,
                                           screenText: framed.cardScreenText) == .savedFrame)
    }

    @Test func aParkedTabIsNeverRead() async throws {
        let (content, workspace, mac) = try Self.setUp(count: 4, parked: [1, 3])
        defer { content.reset() }
        for tab in workspace.tabs { content.prepareCard(for: tab, in: workspace) }
        content.overviewWillAppear(inactive: workspace.tabs)
        for tab in workspace.tabs { _ = content.card(for: tab, in: workspace) }
        await Self.drain(mac)
        #expect(Set(mac.asked) == ["term-0", "term-2"])
        #expect(mac.mostOut == 1)
    }

    /// The grid opening asks again for every card with no frame (the burst that was): still one
    /// read out at a time, and a card the grid built goes before the ones it has not.
    @Test func theGridOpeningSendsNoBurstAndABuiltCardGoesFirst() async throws {
        let (content, workspace, mac) = try Self.setUp(count: 8)
        defer { content.reset() }
        for tab in workspace.tabs { content.prepareCard(for: tab, in: workspace) }
        await Self.settle()
        #expect(mac.asked == ["term-0"])
        // The grid opens while the first read is out and builds two cards near its open tab.
        content.overviewWillAppear(inactive: Array(workspace.tabs.dropFirst()))
        _ = content.card(for: workspace.tabs[6], in: workspace)
        _ = content.card(for: workspace.tabs[5], in: workspace)
        await Self.settle()
        #expect(mac.asked == ["term-0"], "nothing more goes out while one read is out")
        #expect(mac.answer())
        await Self.settle()
        #expect(mac.asked == ["term-0", "term-6"])
        #expect(mac.answer())
        await Self.settle()
        #expect(mac.asked == ["term-0", "term-6", "term-5"])
        await Self.drain(mac)
        #expect(mac.mostOut == 1)
        #expect(Set(mac.asked) == Set(workspace.tabs.map(\.id)))
    }

    /// A read that brings nothing (the link not up yet) lets the next one go.
    @Test func aFailedReadLetsTheNextGo() async throws {
        let (content, workspace, mac) = try Self.setUp(count: 3)
        defer { content.reset() }
        for tab in workspace.tabs { content.prepareCard(for: tab, in: workspace) }
        await Self.settle()
        #expect(mac.answer(nil))
        await Self.settle()
        #expect(mac.asked == ["term-0", "term-1"])
        await Self.drain(mac)
        #expect(mac.asked == ["term-0", "term-1", "term-2"])
        #expect(content.model(forTabID: "term-0")?.cardScreenText == nil)
    }
}
#endif
