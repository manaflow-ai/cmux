// TabsKitStill is iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxTabsKit
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-04, on the zoomed-out tab grid: a running subagent's moving dots, the "Working" row's
/// spinner and "the Apple system loading icon" drew as yellow squares with a red prohibited sign
/// ("potentially, every icon needs to have a zoomed out thing as well?"). Every tab's preview (the
/// dock's still, the grid's card picture, a dragged card) draws every moving view at its rest frame
/// (`cmuxMobileStill`), so no kind of tab shows the placeholder and none redraws per tick.
@MainActor @Suite(.serialized) struct TabPreviewPlaceholderTests {
    final class Silent: AgentSessionSource {
        let summary = AgentSessionSummary(id: "t-work", name: "Ship it", harness: "claude", agentName: "Claude", cwd: "~",
                                          workspaceTitle: "w", macName: "m", status: .running)
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
    }

    static let page = CGSize(width: 402, height: 874)

    /// A chat mid-turn: three subagents at work (each row's moving dots) under the turn's Working row
    /// (its spinner, shimmer and clock), as in Aziz's recording.
    static func workingChat() -> AgentChatStore {
        let store = AgentChatStore(source: Silent())
        store.nextFrame = nil
        let at = Date().addingTimeInterval(-240)
        var events: [AgentSessionEvent] = [
            .userMessage(text: "Revive the coordinator", promptId: "p1", turnId: "t1", attachments: [], at: at),
            .turnStarted(turnId: "t1", at: at),
        ]
        for (index, name) in ["Fix silent first turn", "CLI move scenario", "Design: move on AutoCloud path"].enumerated() {
            let call = "c\(index)"
            events.append(.update(.toolCall(ACPToolCall(id: call, title: "Agent: \(name)", kind: .other, status: .inProgress))))
            events.append(.subagent(AgentSubagentChange(id: "s\(index)", name: name, task: "Wait for API push", state: .running,
                                                        toolCallID: call, at: at.addingTimeInterval(Double(5 + index)))))
        }
        store.apply(.batch(events))
        return store
    }

    struct Pixels {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init(_ image: UIImage) throws {
            let cg = try #require(image.cgImage)
            width = cg.width
            height = cg.height
            var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
            let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                              bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
                return true
            }
            try #require(drawn)
            self.bytes = bytes
        }

        func count(_ match: (Int, Int, Int) -> Bool) -> Int {
            var n = 0
            for p in 0 ..< width * height where match(Int(bytes[p * 4]), Int(bytes[p * 4 + 1]), Int(bytes[p * 4 + 2])) { n += 1 }
            return n
        }

        /// The placeholder SwiftUI draws for a view it cannot draw: a yellow square (255, 204, 0)
        /// under a red prohibited sign.
        var placeholder: Int { count { r, g, b in r > 230 && (180 ... 225).contains(g) && b < 60 } }

        /// Pixels more than a few levels from the first (the ground): what is drawn on it.
        var drawn: Int {
            let r0 = Int(bytes[0]), g0 = Int(bytes[1]), b0 = Int(bytes[2])
            return count { r, g, b in abs(r - r0) > 24 || abs(g - g0) > 24 || abs(b - b0) > 24 }
        }

        static func same(_ a: Pixels, _ b: Pixels) -> Bool { a.width == b.width && a.height == b.height && a.bytes == b.bytes }
    }

    /// The picture beside the result, for a reader to see what was checked.
    static func attach(_ image: UIImage, named name: String) {
        if let png = image.pngData() { Attachment.record(Array(png), named: name) }
    }

    /// A workspace of every kind of tab (an agent chat at work, a terminal, a web page, a simulator),
    /// its working chat the one above.
    static func everyKind() -> (source: WorkspaceTabsSource, tabs: [TabsKitTab]) {
        let store = AppStore.mock(tabMemory: .inMemory())
        let macID = store.workspaces.first?.macID ?? "mac"
        let tabs = [
            WorkspaceTab(id: "t-work", kind: .agent, title: "Claude", subtitle: "Ship it", harness: "claude", agentStatus: .working),
            WorkspaceTab(id: "t-zsh", kind: .terminal, title: "zsh", subtitle: "~"),
            WorkspaceTab(id: "t-docs", kind: .browser, title: "Swift docs", subtitle: "developer.apple.com",
                         url: URL(string: "https://developer.apple.com/documentation/swiftui")),
            WorkspaceTab(id: "t-sim", kind: .simulator, title: "iPhone 17", subtitle: "Simulator"),
        ]
        store.workspaces.append(Workspace(id: "ws-kinds", macID: macID, title: "Kinds", directory: "~", tabs: tabs, lastActivityAt: Date()))
        let sessions = AgentSessionDirectory()
        sessions.adopt(workingChat(), id: "t-work", macID: macID)
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-kinds", sessions: sessions)
        source.rememberPageSize(page)
        return (source, source.tabs)
    }

    /// Every kind of tab's preview, drawn as the dock draws its stills (and a dragged card is drawn),
    /// light and dark: no placeholder anywhere, and each draws its page (a simulator tab with no
    /// stream drew its dark glyph on the still's black ground in light mode: nothing to see).
    @Test(arguments: ["light", "dark"])
    func everyTabKindsPreviewDrawsNoPlaceholder(_ appearance: String) throws {
        let (source, tabs) = Self.everyKind()
        #expect(Set(tabs.map(\.id)).isSuperset(of: ["t-work", "t-zsh", "t-docs", "t-sim"]), "every kind is listed: \(tabs.map(\.id))")
        let style: UIUserInterfaceStyle = appearance == "dark" ? .dark : .light
        for tab in tabs {
            let card = source.card(for: tab).frame(width: Self.page.width, height: Self.page.height)
                .environment(\.colorScheme, appearance == "dark" ? .dark : .light)
            let image = try #require(TabsKitStill.image(card, layout: Self.page, output: CGSize(width: 190, height: 413), scale: 2, style: style),
                                     "\(tab.id) is drawn")
            Self.attach(image, named: "preview-\(appearance)-\(tab.id).png")
            let pixels = try Pixels(image)
            #expect(pixels.placeholder == 0, "\(appearance) \(tab.id): no placeholder, \(pixels.placeholder) yellow pixels")
            #expect(pixels.drawn > 60, "\(appearance) \(tab.id): its page is drawn, \(pixels.drawn) pixels")
        }
    }

    /// The grid's card picture of the working chat (`AgentCardRasterizer.render`): its subagents'
    /// dots and the Working row's spinner at rest, no placeholder.
    @Test(arguments: ["light", "dark"])
    func aWorkingChatsCardPictureDrawsItsSpinnersAtRest(_ appearance: String) throws {
        let feed = AgentCardFeed(store: Self.workingChat())
        try #require(!feed.turns.isEmpty)
        let key = AgentCardRasterKey.current(feed, colorScheme: appearance == "dark" ? .dark : .light, page: Self.page,
                                             visibleHeight: Self.page.height, topInset: 70, bottomInset: 110, scale: 2)
        try #require(key.isDrawable)
        let picture = try #require(AgentCardRasterizer.render(feed, key))
        Self.attach(picture, named: "card-picture-\(appearance)-working-chat.png")
        let pixels = try Pixels(picture)
        #expect(pixels.placeholder == 0, "\(appearance): no placeholder, \(pixels.placeholder) yellow pixels")
        #expect(pixels.drawn > 2000, "\(appearance): the chat is drawn, \(pixels.drawn) pixels")
    }

    /// Each moving view of a chat, in a still: its rest frame is drawn (not blank, not the
    /// placeholder) and, with no clock in it, is the same every time it is drawn.
    @Test func eachMovingViewDrawsItsRestFrameInAStill() throws {
        let views: [(name: String, view: AnyView, steady: Bool)] = [
            // A running subagent's glyph: the agent-thinking spinner (CmuxSpinner's dots).
            ("subagent running", AnyView(SubagentStateGlyph(state: .running)), true),
            // The Working row: the thinking spinner, the shimmering label.
            ("working row", AnyView(HStack(spacing: 8) { SubagentStateGlyph(state: .running); WorkingLabel("Working") }), true),
            // Its clock, read once when the still is drawn (a draw on a second's edge differs).
            ("working clock", AnyView(WorkingLabel("Working", since: Date().addingTimeInterval(-90))), false),
            // A skeleton's shimmer sweep.
            ("skeleton", AnyView(RoundedRectangle(cornerRadius: 7).fill(Color.gray).frame(width: 120, height: 14).cmuxMobileShimmer()), true),
        ]
        for (name, view, steady) in views {
            let content = view.padding(8).background(Color.black).environment(\.colorScheme, .dark).cmuxMobileStill()
            let first = try Pixels(try #require(TabsKitStill.image(content, layout: CGSize(width: 220, height: 60), scale: 2, style: .dark)))
            let again = try Pixels(try #require(TabsKitStill.image(content, layout: CGSize(width: 220, height: 60), scale: 2, style: .dark)))
            #expect(first.placeholder == 0, "\(name): no placeholder")
            #expect(first.drawn > 40, "\(name): its rest frame is drawn, \(first.drawn) pixels")
            if steady { #expect(Pixels.same(first, again), "\(name): the same frame each time") }
        }
    }

    /// A working chat's still holds still: its watch hears nothing while nothing in the chat changes
    /// (no spinner tick, shimmer sweep or clock redraws the dock's still).
    @Test func aWorkingChatsStillHearsNoTick() async throws {
        let (source, tabs) = Self.everyKind()
        let tab = try #require(tabs.first { $0.id == "t-work" })
        let heard = StillTicks()
        // Settings of its own: the views' `@AppStorage` (a tool row's and a code card's Wrap code) read
        // the process's UserDefaults.standard, which a suite beside this one writes per case
        // (AgentCardPictureMatchesLiveTests); the still heard that as a tick (run 49511984880, and
        // alone with that suite on the fleet: `heard 1`). A setting the person changes is a change.
        let domain = "TabPreviewPlaceholderTests.\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: domain))
        defer { settings.removePersistentDomain(forName: domain) }
        let watch = TabsKitStillWatch(source.card(for: tab).frame(width: Self.page.width, height: Self.page.height)
                                          .defaultAppStorage(settings),
                                      layout: Self.page) { heard.count += 1 }
        // Let the chat's own first updates land (a one-off change after the first layout, such as an
        // image loaded off the main thread), then listen. A fixed 300 ms was not enough on a loaded
        // runner: the first update landed after it and was heard as a tick (run 49511984880, `heard
        // 1`). Each settle window re-arms the watch; it is quiet once a window hears nothing. A view
        // that ticks is never quiet for 500 ms, so it fails here by name, not by a lucky timing.
        var quiet = false
        for _ in 0 ..< 40 where !quiet {
            watch.arm()
            heard.count = 0
            try await Task.sleep(for: .milliseconds(500)) // test: a settle window, re-armed until one is quiet
            quiet = heard.count == 0
        }
        try #require(quiet, "the still never went 500 ms without a change: it ticks")
        watch.arm()
        heard.count = 0
        try await Task.sleep(for: .milliseconds(2500))
        #expect(heard.count == 0, "the still heard \(heard.count) ticks in 2.5 s")
    }
}

@MainActor private final class StillTicks {
    var count = 0
}
#endif
