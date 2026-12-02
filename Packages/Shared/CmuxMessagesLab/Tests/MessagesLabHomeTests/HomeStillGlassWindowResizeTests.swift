import AppKit
import CmuxHomeCore
import ObjectiveC
import Testing
@testable import MessagesLabHome

/// Home's compose bar glass draws from private SwiftUI graphs: each glass container renders its glass from a graph in a
/// hosting view inside it, and that host hears every change of the window's geometry; a glass inside a container also
/// asks the container for a layout pass at each such change. In a window drag both rendered again at every step, also
/// for the "+" button, whose place, size and scale in the window a width change leaves as they are (try4 census on the
/// other Mac, 2026-11-30: 4.3 compose bar containers and their graph hosts a window step at an unchanged size). A glass
/// that keeps its place keeps its container and graph from rendering; one that moves or changes size is heard as before.
@MainActor @Suite(.serialized) struct HomeStillGlassWindowResizeTests {
    final class NoWake: ChatWakeScheduler {
        func schedule(after seconds: Double, _ action: @escaping @MainActor @Sendable () -> Void) {}
        func cancel() {}
    }

    static let me = ParticipantID("user_me")

    @MainActor struct Home {
        let window: NSWindow
        let view: MessagesLabHomeView
        var chrome: FieldChrome { view.controller.host.fieldChrome }
    }

    /// Home filling a resizable offscreen window, 900 by 700 pt, with an empty conversation and an empty draft.
    private func home() -> Home {
        let people = [CmuxHomeCore.Participant(id: Self.me, kind: .human, displayName: "Me")]
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let id = ConversationID("conv_still_glass")
        let summary = ConversationSummary(id: id, title: "Chief", participants: people, lastSeq: 0,
                                          createdAt: base, updatedAt: base, readCursors: [:], readCursorTimes: [:])
        let store = HomeStore(source: MockHomeSource(options: .immediate))
        let view = MessagesLabHomeView(store: store, conversation: id, me: Self.me, wake: NoWake())
        var core = ProjectionCore(me: Self.me)
        let (conv, w) = core.install(id, items: [], summary: summary)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        content.autoresizingMask = [.width, .height]
        window.contentView = content
        view.frame = content.bounds
        view.autoresizingMask = [.width, .height]
        content.addSubview(view)
        view.controller.install(conv, windowStart: w.start, total: w.total)
        window.layoutIfNeeded()
        return Home(window: window, view: view)
    }

    /// Steps of a window drag: the frame changes, then the window lays out, as AppKit's live resize does in its
    /// tracking loop. `height` gives each step's content height.
    private static func drag(_ window: NSWindow, steps: Int, height: (Int) -> CGFloat = { _ in 700 }) {
        for step in 0..<steps {
            window.setContentSize(NSSize(width: CGFloat(892 - 4 * step), height: height(step)))
            window.layoutIfNeeded()
        }
    }

    /// The graph host a glass container renders its glass in (a private AppKit hosting view).
    private static func host(of container: NSView) -> NSView? {
        container.subviews.first { NSStringFromClass(type(of: $0)).contains("HostingView") }
    }

    /// Each button container and its graph host, named for the spy.
    private static func watched(_ chrome: FieldChrome) throws -> [String: NSView] {
        let plus = chrome.container, emoji = chrome.emojiContainer
        return ["plus": plus, "plus.graph": try #require(host(of: plus), "SETUP: the + button container's graph host"),
                "emoji": emoji, "emoji.graph": try #require(host(of: emoji), "SETUP: the emoji button container's graph host")]
    }

    @Test func aWindowDragThatLeavesThePlusButtonWhereItWasRendersItsGlassNoMoreAndTheEmojiButtonFollows() throws {
        guard #available(macOS 26.0, *) else { return }
        let home = home()
        defer { home.window.close() }
        try #require(!home.chrome.plusGlass.isHidden && !home.chrome.emojiGlass.isHidden, "SETUP: both buttons shown at 900 pt")
        let plusPlace = home.chrome.rect(of: home.chrome.plusGlass)
        let layouts = LayoutSpy(watching: try Self.watched(home.chrome))
        defer { layouts.stop() }

        Self.drag(home.window, steps: 24)
        print("STILL-LABGLASS width steps=24 \(layouts.summary)")
        #expect(home.chrome.rect(of: home.chrome.plusGlass) == plusPlace, "SETUP: a width change leaves the + button where it was")
        #expect(layouts["emoji"] >= 24 && layouts["emoji.graph"] >= 24,
                "SETUP: AppKit lays out the moving emoji button's container and renders its graph at each step (\(layouts.summary))")
        #expect(layouts["plus"] == 0, "the + button's container, which kept its place, laid out in \(layouts["plus"]) of 24 window steps")
        #expect(layouts["plus.graph"] == 0, "and rendered its glass graph in \(layouts["plus.graph"]) of 24")
    }

    /// A height change moves the compose bar, "+" button too: each step is heard, as before.
    @Test func aWindowDragThatMovesThePlusButtonRendersItsGlassAtEachStep() throws {
        guard #available(macOS 26.0, *) else { return }
        let home = home()
        defer { home.window.close() }
        let layouts = LayoutSpy(watching: try Self.watched(home.chrome))
        defer { layouts.stop() }

        Self.drag(home.window, steps: 12) { 704 + 4 * CGFloat($0) }
        #expect(layouts["plus.graph"] >= 12 && layouts["emoji.graph"] >= 12, "each step moved both buttons: \(layouts.summary)")

        // From its new place, a width drag again leaves the + button alone.
        layouts.reset()
        Self.drag(home.window, steps: 6) { _ in 748 }
        #expect(layouts["plus.graph"] == 0, "at its new place: \(layouts["plus.graph"]) renders in 6 width steps")
        #expect(layouts["emoji.graph"] >= 6, "the emoji button follows each step (\(layouts.summary))")
    }

    /// Home moved to another window and back hears the window it is in: what each glass heard last is forgotten when it
    /// moves to another window, and its graph host keeps hearing changes after it.
    @Test func theComposeBarMovedToAnotherWindowHearsThatWindowsChanges() throws {
        guard #available(macOS 26.0, *) else { return }
        let home = home()
        defer { home.window.close() }
        Self.drag(home.window, steps: 4)
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled, .resizable],
                             backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        content.autoresizingMask = [.width, .height]
        other.contentView = content
        content.addSubview(home.view)
        other.layoutIfNeeded()
        let layouts = LayoutSpy(watching: try Self.watched(home.chrome))
        defer { layouts.stop() }

        other.setContentSize(NSSize(width: 900, height: 720))
        other.layoutIfNeeded()
        #expect(layouts["plus.graph"] >= 1, "in the other window, a move renders the + button's glass (\(layouts.summary))")

        layouts.reset()
        home.view.removeFromSuperview()
        home.window.contentView?.addSubview(home.view)
        home.view.frame = home.window.contentView?.bounds ?? .zero
        home.window.layoutIfNeeded()
        home.window.setContentSize(NSSize(width: 860, height: 740))
        home.window.layoutIfNeeded()
        #expect(layouts["plus.graph"] >= 1, "back in its window, a move renders the + button's glass (\(layouts.summary))")
    }
}

/// Counts `-[NSView layout]` calls of the watched views (test only), by name.
@MainActor
final class LayoutSpy {
    private static var counts: [ObjectIdentifier: Int] = [:]
    private static var original: (Method, IMP)?
    private let names: [String: ObjectIdentifier]

    init(watching views: [String: NSView]) {
        names = views.mapValues { ObjectIdentifier($0) }
        Self.counts = Dictionary(uniqueKeysWithValues: names.values.map { ($0, 0) })
        guard Self.original == nil, let method = class_getInstanceMethod(NSView.self, #selector(NSView.layout)) else { return }
        let imp = method_getImplementation(method)
        typealias Fn = @convention(c) (AnyObject, Selector) -> Void
        let call = unsafeBitCast(imp, to: Fn.self)
        let selector = #selector(NSView.layout)
        let block: @convention(block) (AnyObject) -> Void = { view in
            MainActor.assumeIsolated { // main-proof: AppKit lays views out on the main thread
                let id = ObjectIdentifier(view)
                if Self.counts[id] != nil { Self.counts[id, default: 0] += 1 }
            }
            call(view, selector)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
        Self.original = (method, imp)
    }

    subscript(name: String) -> Int { names[name].flatMap { Self.counts[$0] } ?? -1 }

    var summary: String { names.keys.sorted().map { "\($0)=\(self[$0])" }.joined(separator: " ") }

    func reset() { for id in names.values { Self.counts[id] = 0 } }

    func stop() {
        if let (method, imp) = Self.original { method_setImplementation(method, imp) }
        Self.original = nil
        Self.counts = [:]
    }
}
