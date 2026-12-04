// The chat engines bench's view of a transcript engine (ChatEngineBenchUITests). Compiled in every build so an
// engine registers without `#if`; only DEBUG and Demo builds' bench recorder reads it.
#if os(iOS)
import UIKit

/// One transcript row as drawn this frame: a stable id (the same row keeps its id while it streams,
/// grows or moves) and its frame in window coordinates, from presentation layers where the engine
/// animates.
struct ChatBenchRow: Equatable {
    let id: String
    let frame: CGRect
}

/// What an engine tells the bench (``ChatBench``) about its transcript. Every engine on screen
/// registers one with `ChatBench.attach(_:)`; the current engine's is `ChatTranscriptList`'s.
@MainActor
protocol ChatBenchProbe: AnyObject {
    /// The transcript's scroll view, when the engine has one the bench may move by its offset
    /// (nil: the engine implements ``benchScroll(by:)`` and ``benchIsUserMoving`` itself).
    var benchScrollView: UIScrollView? { get }
    /// The rows on screen this frame, top to bottom, in window coordinates.
    func benchVisibleRows(in window: UIWindow) -> [ChatBenchRow]
    /// Moves the transcript by `dy` points of content with no finger (positive: toward newer rows),
    /// as a steady finger would; returns how far it moved (0 at an end).
    func benchScroll(by dy: CGFloat) -> CGFloat
    /// The transcript's position: 0 at the oldest row loaded, 1 at the bottom.
    var benchPosition: CGFloat { get }
    /// A finger, a coast or a bounce moves the transcript now (frames the drift meter skips).
    var benchIsUserMoving: Bool { get }
    /// The view the transcript draws in (default: ``benchScrollView``): of the transcripts attached,
    /// the bench measures the one whose view covers the window's centre (a pager keeps neighbour
    /// chats loaded beside the one on screen).
    var benchView: UIView? { get }
    /// The engine's own running counts (e.g. frames a row showed no pixels yet, main-thread fallback draws,
    /// cell reuses), default none: each phase's result carries their change over the phase as `engine`.
    /// The judge reads them as the engine's account, beside the bench's own meters.
    var benchCounters: [String: Double] { get }
}

extension ChatBenchProbe {
    var benchView: UIView? { benchScrollView }
    var benchCounters: [String: Double] { [:] }

    func benchScroll(by dy: CGFloat) -> CGFloat {
        guard let scroll = benchScrollView else { return 0 }
        let top = -scroll.adjustedContentInset.top
        let bottom = max(top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        let from = scroll.contentOffset.y
        let to = min(max(from + dy, top), bottom)
        scroll.contentOffset.y = to
        return to - from
    }

    var benchPosition: CGFloat {
        guard let scroll = benchScrollView else { return 1 }
        let top = -scroll.adjustedContentInset.top
        let bottom = max(top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        return bottom - top < 1 ? 1 : (scroll.contentOffset.y - top) / (bottom - top)
    }

    var benchIsUserMoving: Bool {
        guard let scroll = benchScrollView else { return false }
        return scroll.isTracking || scroll.isDecelerating || scroll.isDragging
    }
}

/// The engine on screen, for the bench recorder. An engine attaches when its transcript appears (and again
/// when it comes back on screen); the latest attached one is measured.
@MainActor
enum ChatBench {
    private final class Weak { weak var probe: (any ChatBenchProbe)? }
    private static var attached: [Weak] = []

    /// The transcript on screen now: of those attached and alive, the one whose view (in a window,
    /// shown) covers the window's centre, else the latest attached.
    static var probe: (any ChatBenchProbe)? {
        attached.removeAll { $0.probe == nil }
        let live = attached.compactMap(\.probe)
        for probe in live.reversed() {
            guard let view = probe.benchView, let window = view.window, !view.isHidden, view.alpha > 0.01 else { continue }
            let frame = ChatBenchRows.drawnFrame(view, in: window)
            if frame.contains(CGPoint(x: window.bounds.midX, y: window.bounds.midY)) { return probe }
        }
        return live.last
    }

    static func attach(_ probe: any ChatBenchProbe) {
        attached.removeAll { $0.probe == nil || $0.probe === probe }
        let entry = Weak()
        entry.probe = probe
        attached.append(entry)
    }

    static func detach(_ probe: any ChatBenchProbe) {
        attached.removeAll { $0.probe == nil || $0.probe === probe }
    }

    private final class ChatBox {
        weak var store: AgentChatStore?
        weak var surface: AgentChatSurface?
    }
    private static let chat = ChatBox()

    /// The chat on screen, registered by its transcript (`AgentChatTranscript`) whatever engine
    /// draws it: the recorder sends the streamed prompt through its store and clears its composer.
    static var store: AgentChatStore? { chat.store }
    static var surface: AgentChatSurface? { chat.surface }

    /// The pager keeps neighbour chats laid out beside the one on screen, and each registers as it
    /// renders: only the bench chat's (`ChatBenchFixture.isBenchChat`) counts, so the streamed prompt and the
    /// composer the recorder clears are the bench chat's, never a neighbour's.
    static func showing(store: AgentChatStore, surface: AgentChatSurface) {
        #if DEBUG
        guard ChatBenchFixture.isBenchChat(store.summary.id) else { return }
        #endif
        chat.store = store
        chat.surface = surface
    }

    /// When Jump to Bottom last ran (`AgentChatSurface.scrollToBottom`), for the recorder's landing time.
    private(set) static var jumpedAt: CFTimeInterval?

    static func noteJump() { jumpedAt = CACurrentMediaTime() }
}

/// The rows of a UIKit list as drawn: each visible view whose `identify` gives an id, its
/// presentation frame in the window. For engines whose rows are views or cells.
@MainActor
enum ChatBenchRows {
    static func drawnFrame(_ view: UIView, in window: UIWindow) -> CGRect {
        var layer: CALayer = view.layer
        var rect = (layer.presentation() ?? layer).bounds
        while let superlayer = layer.superlayer {
            let p = layer.presentation() ?? layer
            rect = p.convert(rect, to: superlayer.presentation() ?? superlayer)
            if superlayer === window.layer { break }
            layer = superlayer
        }
        return rect
    }
}
#endif
