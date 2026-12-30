public import AppKit
import CmuxNextCompat

/// Captures platform-owned wake state and its optional native cover. Eligibility remains with
/// the hibernation planner: only untouched New Tabs can reach this path without a session.
@MainActor
public struct AgentPaneHibernationCapture {
    let view: AgentPaneView

    /// The hidden page whose platform state and frame may be retained.
    public init(view: AgentPaneView) { self.view = view }

    /// Whether the page is still mounted where the user can see it.
    public var isOnScreen: Bool { view.window != nil && !view.isHiddenOrHasHiddenAncestor }

    /// Whether the person can see the page now: mounted on screen in a window that is visible, not
    /// miniaturized and not fully covered (the same sight app health times pages by,
    /// ``PageWebView/isShownForHealth``). Not input idleness: a chat someone only reads is in sight.
    public var isInSight: Bool {
        guard isOnScreen, let window = view.window else { return false }
        return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    /// A bounded, appearance-tagged frame for hidden-page hibernation. The caller retains the
    /// page if this cannot produce the snapshot that covers its next first frame.
    public func frame() async -> (image: CGImage, size: NSSize, appearance: NSAppearance.Name?)? {
        let appearance = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        if let cover = AgentPageDrawnParking.hiddenCover(of: view, appearance: appearance),
           let cg = cover.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return (cg, cover.size, appearance)
        }
        let frame = try? await MainThreadEngineStart.shared.race(deadline: .now + .seconds(2)) { @MainActor in
            await self.view.pageImage(for: .released).flatMap { image in image.cgImage(forProposedRect: nil, context: nil, hints: nil).map { ($0, image.size, appearance) } }
        }
        return frame.flatMap { $0 }
    }

    /// Reads restorable state and holds a usable cover when the page's engine can draw it.
    /// What the page says it cannot hand back keeps it (``AgentPaneWakeState/keepReason(_:hasHandshake:)``).
    public func capture(
        key: String, images: AgentPaneLaunchImages, requiresFrame: Bool,
        wake: @MainActor (AgentPaneView) async -> AgentPaneWakeState?,
        snapshot: @MainActor (AgentPaneView) async -> (image: CGImage, size: NSSize, appearance: NSAppearance.Name?)?
    ) async -> (wake: AgentPaneWakeState?, kept: String?) {
        let wasNewTab = view.model.newTab != nil
        let state = await wake(view)
        if let reason = AgentPaneWakeState.keepReason(state, hasHandshake: view.model.hasHandshake) { return (state, reason) }
        // Chromium draws over native covers. An untouched New Tab instead uses its native
        // context to rebuild. Never capture that hidden CEF surface: CEFThumbnail documents
        // the renderer-exit crash in the pinned engine's hidden capture path.
        let needsCover = requiresFrame && (view.model.newTab == nil || !view.pageDrawsOverCovers)
        // A New Tab may have become a chat while wake state was read. The default never
        // captures hidden Chromium; a new chat will stay loaded without its required cover.
        let skipsCapture = view.pageDrawsOverCovers && (wasNewTab || view.model.newTab != nil || requiresFrame)
        let frame = skipsCapture ? nil : await snapshot(view)
        var held = false
        if let frame { held = await images.hold(key, frame, of: view) } else if !skipsCapture { images.noteKeptPicture("none") }
        return (state, needsCover && !held ? "no usable first frame" : nil)
    }
}

extension AgentPaneLaunchImages {
    /// Holds `frame`, a picture of `view`'s page (``AgentPaneHibernationCapture/frame()``), as tab `key`'s frame, with
    /// where the page's web contents lie in the view and the view's size: a pane whose content area has that size
    /// gets it back and draws it there (``takePicture(_:size:appearance:where:)``). The view fills its pane's
    /// content area, or keeps the size it had there once it left it.
    @discardableResult
    public func hold(_ key: String, _ frame: (image: CGImage, size: NSSize, appearance: NSAppearance.Name?), of view: AgentPaneView) async -> Bool {
        await hold(key, frame.image, page: CGRect(origin: view.pictureArea.origin, size: frame.size), pane: view.bounds.size,
                   appearance: frame.appearance)
    }
}
