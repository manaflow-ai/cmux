import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextWakeups
import ObjectiveC

/// The debug switch beside the React pane (`CMUX_METAL_TRANSCRIPT=1`, or `debug.metal_transcript` `live`): an agent
/// chat pane keeps the React page, composer included, on its left half and draws the same chat's records in a
/// ``MetalTranscriptNSView`` on its right half, fed by the frames the page gets (``AgentPaneMetalFeed``).
///
/// Each pane holds its own side (an associated object): on from the launch switch, or as `live` set it on the panes
/// in the app's windows then.
@MainActor
final class AgentPaneMetalSide {
    private static var key: UInt8 = 0

    let view: MetalTranscriptNSView
    /// This pane's switch: its view shows and its feed reads frames while it is on.
    private(set) var on = MetalTranscriptDebug.isEnabled
    private(set) var feed: AgentPaneMetalFeed?
    /// The newest seq the view has drawn (an injected record goes after it).
    private var newestSeq = 0

    private init?() {
        Self.registerIcons()
        guard let view = MetalTranscriptNSView(presenter: MacAgentPanePresenter(selectionBase: Self.selectionBase))
        else { return nil }
        self.view = view
        feed = AgentPaneMetalFeed { [weak self] change, newest in
            MainDelivery().run { self?.apply(change, newest: newest) }
        }
    }

    /// The pane draws its icons from the cmux icon pack, not SF Symbols: each one the presenter names is registered
    /// as a named image under its atlas name (``MacAgentPaneMarks/icon(_:)``), which the atlas looks up by name.
    private static func registerIcons() {
        for name in MacAgentPaneMarks.packIcons where NSImage(named: MacAgentPaneMarks.icon(name)) == nil {
            let image = NSImage.icon(IconName(name), size: 20)
            image.isTemplate = true
            image.setName(MacAgentPaneMarks.icon(name))
        }
    }

    /// The theme's selection colour (`Palette.textSelection`, the page's `--cmux-text-selection`) in light and dark.
    private static var selectionBase: (light: RGBA, dark: RGBA)? {
        func resolved(_ name: NSAppearance.Name) -> RGBA? {
            guard let appearance = NSAppearance(named: name) else { return nil }
            var color: NSColor?
            appearance.performAsCurrentDrawingAppearance { color = Palette.textSelection.usingColorSpace(.sRGB) }
            guard let color else { return nil }
            return RGBA(Float(color.redComponent), Float(color.greenComponent), Float(color.blueComponent), Float(color.alphaComponent))
        }
        guard let light = resolved(.aqua), let dark = resolved(.darkAqua) else { return nil }
        return (light, dark)
    }

    /// `pane`'s side; made when `create` (on with the launch switch).
    private static func side(of pane: AgentPaneView, create: Bool) -> AgentPaneMetalSide? {
        if let side = objc_getAssociatedObject(pane, &key) as? AgentPaneMetalSide { return side }
        guard create, let side = AgentPaneMetalSide() else { return nil }
        side.view.onOpenLink = { [weak pane] url in pane?.openURL(url, []) }
        side.view.onControl = { [weak pane, weak side] item, action in
            guard let pane, let side else { return }
            AgentPaneMetalControls(pane: pane, view: side.view, feed: side.feed).run(action, item: item)
        }
        objc_setAssociatedObject(pane, &key, side, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return side
    }

    /// The agent panes in the app's windows (`live`, `inject` and `select` reach these).
    private static var panes: [AgentPaneView] {
        func panes(in view: NSView) -> [AgentPaneView] {
            (view as? AgentPaneView).map { [$0] } ?? view.subviews.flatMap { panes(in: $0) }
        }
        return NSApp.windows.compactMap(\.contentView).flatMap { panes(in: $0) }
    }

    /// The page's frame in `frame`: its left half while the pane's switch is on, the Metal transcript on the right.
    static func split(_ pane: AgentPaneView, _ frame: NSRect) -> NSRect {
        guard let side = side(of: pane, create: MetalTranscriptDebug.isEnabled), side.on else {
            side(of: pane, create: false)?.view.removeFromSuperview()
            return frame
        }
        if side.view.superview !== pane { pane.addSubview(side.view) }
        let half = (frame.width / 2).rounded(.down)
        side.view.frame = NSRect(x: frame.minX + half, y: frame.minY, width: frame.width - half, height: frame.height)
        return NSRect(x: frame.minX, y: frame.minY, width: half, height: frame.height)
    }

    static func feed(_ pane: AgentPaneView, _ frames: [String]) {
        guard !frames.isEmpty, let side = side(of: pane, create: MetalTranscriptDebug.isEnabled), side.on else { return }
        side.feed?.take(frames, session: pane.model.sessionId)
    }

    /// Turns the switch on or off in every pane on screen. On, each pane's page loads again (keeping its draft) so
    /// its whole chat flows past the Metal side, not only what arrives from now on.
    static func setEnabled(_ on: Bool) {
        for pane in panes {
            guard let side = side(of: pane, create: on), side.on != on else { continue }
            side.on = on
            pane.needsLayout = true
            if on { pane.reloadForPerson() }
        }
    }

    /// `debug.metal_transcript` `inject`: `items` as the daemon's records into the chat of the pane showing
    /// `session` (or the first pane with a Metal side), so the page and the Metal side draw the same records.
    /// Returns the pane's session and how many frames went in.
    static func inject(_ items: [TranscriptItem], session: String?) -> (session: String, frames: Int)? {
        guard let pane = panes.first(where: {
            side(of: $0, create: false)?.on == true && (session == nil || $0.model.sessionId == session)
        }), let id = pane.model.sessionId, let socket = pane.model.transport.socket,
            let side = side(of: pane, create: false) else { return nil }
        var records = AgentPaneMetalInject(session: id, after: side.newestSeq)
        records.add(items)
        records.finishTurn()
        for frame in records.frames { socket.receiveLocalReply(frame) }
        return (id, records.frames.count)
    }

    /// Every live side's view (DEBUG automation: `debug.metal_transcript` `select`).
    static var views: [MetalTranscriptNSView] { panes.compactMap { side(of: $0, create: false) }.filter(\.on).map(\.view) }
    static var paneCount: Int { views.count }

    private func apply(_ change: AgentPaneMetalFeed.Change, newest: Int) {
        newestSeq = newest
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
