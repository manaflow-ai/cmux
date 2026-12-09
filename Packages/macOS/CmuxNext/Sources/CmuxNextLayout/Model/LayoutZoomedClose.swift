import Foundation

/// Optimistic unzoom-and-close helpers for closing a zoomed pane that has sibling panes
/// in `unzoomedLayout`, kept outside `LayoutModel` so `LayoutModel` does not grow.
enum LayoutZoomedClose {
    static func screenContains(_ pane: PaneID, in screen: LayoutScreen) -> Bool {
        screen.contains(pane)
            || screen.unzoomedLayout?.contains(pane) == true
            || screen.unzoomedFloating.contains { $0.pane == pane }
    }

    static func sizingScreen(_ screen: LayoutScreen) -> LayoutScreen {
        guard screen.zoomed, let unzoomed = screen.unzoomedLayout else { return screen }
        var copy = screen; copy.zoomed = false; copy.layout = unzoomed; return copy
    }

    static func closable(_ pane: PaneID, in screens: [LayoutScreen],
                         paneCloses: [PaneID: PaneCloseHold]) -> (screen: LayoutScreen, baseLayout: ScreenLayout)? {
        guard paneCloses[pane] == nil, let screen = screens.first(where: { $0.layout.contains(pane) }) else { return nil }
        if !screen.zoomed { return (screen, screen.layout) }
        guard let unzoomed = screen.unzoomedLayout, unzoomed.contains(pane) else { return nil }
        return (screen, unzoomed)
    }

    static func unzoomIfClosing(_ screen: inout LayoutScreen, paneCloses: [PaneID: PaneCloseHold]) -> ScreenLayout {
        guard screen.zoomed,
              let unzoomed = screen.unzoomedLayout,
              paneCloses.keys.contains(where: screen.layout.contains) else {
            return screen.layout
        }
        screen.zoomed = false
        screen.coveredPanes = nil
        screen.presented = false
        screen.floating = screen.unzoomedFloating
        screen.unzoomedLayout = nil
        screen.unzoomedFloating = []
        return unzoomed
    }
}
