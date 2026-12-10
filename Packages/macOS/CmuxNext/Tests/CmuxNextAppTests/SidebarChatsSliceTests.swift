import AppKit
import CmuxNextSettings
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxVisibleRows
import CmuxVisibleRowsTesting
import Foundation
import Testing

/// The native chat history block virtualizes its rows against `visibleRect` plus overscan: only
/// rows in view are realized, scrolling one row configures O(1) rows regardless of list size (100
/// vs 10,000), and scrolling past the block recycles every row view.
@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarChatsSliceTests {
    @Test func onlyVisibleRowsAreRealizedAndOffscreenRecyclesAll() async throws {
        let block = try await SidebarChatsBlock(chats: 200)
        defer { block.close() }
        #expect(block.host.rowViewsAlive > 0)
        #expect(block.host.rowViewsAlive < 50, "realized \(block.host.rowViewsAlive) rows for 200 chats")

        _ = block.host.listWork.take()
        block.rename(2)
        #expect(block.host.listWork.take().rowsConfigured == 1, "renaming one chat reconfigured only that row")

        block.scroll(to: block.host.frame.maxY + 500)
        #expect(block.host.rowViewsAlive == 0, "scrolled past the block kept \(block.host.rowViewsAlive) rows alive")
    }

    @Test func perScrollWorkIsTheSameAt100And10000Chats() async throws {
        var readings: [Int: ListWorkMeter.Reading] = [:]
        var alive: [Int: Int] = [:]
        for n in VisibleRowsContract.sizes {
            let block = try await SidebarChatsBlock(chats: n)
            defer { block.close() }
            _ = block.host.listWork.take()
            block.scroll(by: block.pitch)
            readings[n] = block.host.listWork.take()
            alive[n] = block.host.rowViewsAlive
            print("sidebar-chats-native n=\(n) scroll=\(readings[n].map(\.description) ?? "-") alive=\(alive[n] ?? 0)")
        }
        #expect(readings[100] == readings[10_000])
        #expect(alive[100] == alive[10_000])
    }

    @Test func visibleRows() async throws {
        try await VisibleRowsContract.check(SidebarChatsRows.self)
    }
}

/// An Earlier block of `chats` chats in a 240 x 400 scrolling list, 200 pt under the list's top.
@MainActor final class SidebarChatsBlock {
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    let host = SidebarChatHistoryHost(part: .earlier)
    let window: NSWindow
    let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
    var clip: NSClipView { scrollView.contentView }
    var pitch: CGFloat { SidebarLayoutMetrics.standard.rowHeight + SidebarLayoutMetrics.standard.rowSpacing }
    private(set) var chats: [SidebarHistoryChat]

    init(chats count: Int) async throws {
        _ = NSApplication.shared
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        chats = (0..<count).map { SidebarHistoryChat(id: "c\($0)", title: "chat \($0)", updatedAt: start.addingTimeInterval(-Double($0) * 60)) }
        window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 240, height: 400), styleMask: [.borderless],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        let state = self.state
        let height = state.earlierHeight(.standard)
        let document = Document(frame: NSRect(x: 0, y: 0, width: 240, height: 200 + height + 800))
        scrollView.documentView = document
        host.frame = NSRect(x: 0, y: 200, width: 240, height: height)
        document.addSubview(host)
        host.show(state, metrics: .standard, width: 240)
        host.isHidden = false
        window.orderFrontRegardless()
        scroll(to: 200)
    }

    var state: SidebarChatHistoryState {
        let byID = Dictionary(uniqueKeysWithValues: chats.map { ($0.id, $0) })
        return SidebarChatHistoryState.make(newest: chats, chat: { byID[$0] }, live: [], pinned: [], limit: chats.count, folded: false)
    }

    var viewportRows: Int {
        let shown = host.visibleRect
        return shown.isEmpty ? 0 : Int((shown.height / pitch).rounded(.up))
    }

    func scroll(by dy: CGFloat) { scroll(to: clip.bounds.minY + dy) }

    func scroll(to y: CGFloat) {
        clip.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(clip)
        host.realizeVisibleRows()
    }

    func rename(_ index: Int) {
        let chat = chats[index]
        chats[index] = SidebarHistoryChat(id: chat.id, title: chat.title + " renamed", updatedAt: chat.updatedAt)
        host.show(state, metrics: .standard, width: 240)
    }

    func close() { window.close() }
}

@MainActor final class SidebarChatsList: VisibleRowsList {
    let host: SidebarChatHistoryHost
    init(_ host: SidebarChatHistoryHost) { self.host = host }
    var listWork: ListWorkMeter { host.listWork }
    var rowViewsAlive: Int { host.rowViewsAlive }
}

@MainActor final class SidebarChatsRows: VisibleRowsFixture {
    static let name = "sidebar chats"
    let block: SidebarChatsBlock
    let list: SidebarChatsList

    init(rows: Int) async throws {
        block = try await SidebarChatsBlock(chats: rows)
        list = SidebarChatsList(block.host)
    }

    var viewportRows: Int { block.viewportRows }

    func changeOneItem() async throws {
        block.rename(2)
    }

    func scrollOneRow() async throws -> Bool {
        block.scroll(by: block.pitch)
        return true
    }

    func resizeOneStep() async throws -> Bool { false }

    func close() { block.close() }
}
