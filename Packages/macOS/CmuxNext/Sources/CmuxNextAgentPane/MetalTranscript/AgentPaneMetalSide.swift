#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import ObjectiveC

/// The debug switch beside the React pane (`CMUX_METAL_TRANSCRIPT=1`, or `debug.metal_transcript` `live`): an agent
/// chat pane keeps the React page, composer included, on its left half and draws the same chat's records in a
/// ``MetalTranscriptNSView`` on its right half, fed by the frames the page gets (``AgentPaneMetalFeed``).
@MainActor
final class AgentPaneMetalSide {
    static var enabled = MetalTranscriptDebug.isEnabled
    private static let panes = NSHashTable<AgentPaneView>.weakObjects()
    private static var key: UInt8 = 0

    let view: MetalTranscriptNSView
    private var feed: AgentPaneMetalFeed?

    private init?() {
        guard let view = MetalTranscriptNSView(presenter: MacAgentPanePresenter()) else { return nil }
        self.view = view
        feed = AgentPaneMetalFeed { [weak self] change in
            guard let self else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self.apply(change) } }
        }
    }

    private static func side(of pane: AgentPaneView, create: Bool) -> AgentPaneMetalSide? {
        if let side = objc_getAssociatedObject(pane, &key) as? AgentPaneMetalSide { return side }
        guard create, let side = AgentPaneMetalSide() else { return nil }
        side.view.onOpenLink = { [weak pane] url in pane?.openURL(url, []) }
        objc_setAssociatedObject(pane, &key, side, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return side
    }

    /// The page's frame in `frame`: its left half while the switch is on, the Metal transcript placed on the right.
    static func split(_ pane: AgentPaneView, _ frame: NSRect) -> NSRect {
        panes.add(pane)
        guard enabled, let side = side(of: pane, create: true) else {
            if let side = side(of: pane, create: false) {
                side.view.removeFromSuperview()
                objc_setAssociatedObject(pane, &key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            }
            return frame
        }
        if side.view.superview !== pane { pane.addSubview(side.view) }
        let half = (frame.width / 2).rounded(.down)
        side.view.frame = NSRect(x: frame.minX + half, y: frame.minY, width: frame.width - half, height: frame.height)
        return NSRect(x: frame.minX, y: frame.minY, width: half, height: frame.height)
    }

    static func feed(_ pane: AgentPaneView, _ frames: [String]) {
        guard enabled, !frames.isEmpty, let side = side(of: pane, create: true) else { return }
        side.feed?.take(frames, session: pane.model.sessionId)
    }

    /// Turns the switch on or off in every pane. On, each pane's page loads again (keeping its draft) so its whole
    /// chat flows past the Metal side, not only what arrives from now on.
    static func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        for pane in panes.allObjects {
            pane.needsLayout = true
            if on { pane.reloadForPerson() }
        }
    }

    /// `debug.metal_transcript` `inject`: `items` as the daemon's records into the chat of the pane showing
    /// `session` (or the first pane with a Metal side), so the page and the Metal side draw the same records.
    /// Returns the pane's session and how many frames went in.
    static func inject(_ items: [TranscriptItem], session: String?) -> (session: String, frames: Int)? {
        guard let pane = panes.allObjects.first(where: {
            side(of: $0, create: false) != nil && (session == nil || $0.model.sessionId == session)
        }), let id = pane.model.sessionId, let socket = pane.model.transport.socket,
            let side = side(of: pane, create: false) else { return nil }
        var records = AgentPaneMetalInject(session: id, after: side.feed?.newestSeq ?? 0)
        records.add(items)
        records.finishTurn()
        for frame in records.frames { socket.receiveLocalReply(frame) }
        return (id, records.frames.count)
    }

    /// Every live side's view (DEBUG automation: `debug.metal_transcript` `select`).
    static var views: [MetalTranscriptNSView] { panes.allObjects.compactMap { side(of: $0, create: false)?.view } }
    static var paneCount: Int { panes.allObjects.filter { side(of: $0, create: false) != nil }.count }

    private func apply(_ change: AgentPaneMetalFeed.Change) {
        switch change {
        case .reset(let items, let images):
            view.setItems(items)
            for (id, data) in images { setImage(data, id) }
            view.scrollToBottom()
        case .ops(let ops):
            for op in ops {
                switch op {
                case .append(let item): view.append([item])
                case .appendText(let bytes): view.appendText(bytes)
                case .replace(let index, let item): view.replaceItem(at: index, with: item)
                case .image(let id, let data): setImage(data, id)
                case .rebuild: break
                }
            }
        }
    }

    private func setImage(_ base64: String, _ id: String) {
        guard let data = Data(base64Encoded: base64), let image = NSBitmapImageRep(data: data)?.cgImage else { return }
        view.surface.setImage(image, forItemID: id)
        view.setNeedsRedraw()
    }
}
#endif

import AppKit

extension AgentPaneView {
    /// The page's frame: `frame`, or its left half beside the Metal transcript (DEBUG, ``AgentPaneMetalSide``).
    func metalSplit(_ frame: NSRect) -> NSRect {
        #if DEBUG || CMUX_BENCH_HOOKS
        return AgentPaneMetalSide.split(self, frame)
        #else
        return frame
        #endif
    }

    /// A push to the page, read by the Metal side too while the switch is on (DEBUG).
    func metalFeed(_ event: AgentPaneTransportEvent) {
        #if DEBUG || CMUX_BENCH_HOOKS
        AgentPaneMetalSide.feed(self, event.frames)
        #endif
    }
}
