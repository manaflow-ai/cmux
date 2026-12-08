import AppKit
import CmuxNextSidebar
import CmuxNextUpdater

/// Static `SidebarUpdateSurfaces` provider for the Sidebar Cards Playground so every real
/// `SidebarView` mounts real native `UpdatedCardView`, `UpdatedNotesView`, and
/// `UpdateReadyHighlightsView` surfaces synchronously with sample data.
@MainActor
final class StaticSidebarUpdateSurfaces: SidebarUpdateSurfaces {
    private let updatedText: UpdatedCardText
    private let readyText: UpdatedCardText

    init(updated: UpdatedCardText, ready: UpdatedCardText? = nil) {
        self.updatedText = updated
        self.readyText = ready ?? updated
    }

    func island(_ kind: SidebarUpdateSurfaceKind) -> any SidebarSurfaceIsland {
        switch kind {
        case .updated:
            UpdatedIsland(text: updatedText)
        case .updatedNotes:
            NotesIsland(text: updatedText)
        case .ready:
            ReadyIsland(text: readyText)
        }
    }

    @MainActor
    private final class UpdatedIsland: SidebarSurfaceIsland {
        private let card = UpdatedCardView()
        var view: NSView { card }
        var onHeightChange: (() -> Void)?
        var onAction: (() -> Void)?
        var onDismiss: (() -> Void)?
        var onDrag: ((SidebarCardDrag) -> Void)? {
            get { card.onDrag }
            set { card.onDrag = newValue }
        }
        var contentHeight: CGFloat { contentHeight(width: card.bounds.width) }
        func contentHeight(width: CGFloat) -> CGFloat { width <= 0 ? 0 : card.fittingHeight(width: width) }
        var titleLineMid: CGFloat { card.titleLineMid }
        var contentSettled: Bool { true }
        var paintsOwnGlass: Bool { false }

        init(text: UpdatedCardText) {
            card.text = text
            card.onResize = { [weak self] in self?.onHeightChange?() }
        }

        func close() {}
        func setPlace(_ place: SidebarCardPlace) { card.place = place }
    }

    @MainActor
    private final class NotesIsland: SidebarSurfaceIsland {
        private let notes = UpdatedNotesView()
        var view: NSView { notes }
        var onHeightChange: (() -> Void)?
        var onAction: (() -> Void)?
        var onDismiss: (() -> Void)?
        var contentWidth: CGFloat { 340 }
        var contentHeight: CGFloat { notes.fittingHeight(width: contentWidth) }
        var contentSettled: Bool { true }
        var paintsOwnGlass: Bool { false }

        init(text: UpdatedCardText) {
            notes.text = text
            notes.onOpen = { [weak self] _ in self?.onAction?() }
            notes.onOtherBuilds = { [weak self] in self?.onAction?() }
        }

        func close() {}
    }

    @MainActor
    private final class ReadyIsland: SidebarSurfaceIsland {
        private let ready = UpdateReadyHighlightsView()
        var view: NSView { ready }
        var onHeightChange: (() -> Void)?
        var onAction: (() -> Void)?
        var onDismiss: (() -> Void)?
        var contentWidth: CGFloat { ready.preferredWidth }
        var contentHeight: CGFloat { ready.fittingHeight(width: contentWidth) }
        var contentSettled: Bool { true }
        var paintsOwnGlass: Bool { false }

        init(text: UpdatedCardText) {
            ready.text = text
            ready.onOpen = { [weak self] _ in self?.onAction?() }
            ready.onHeightChange = { [weak self] in self?.onHeightChange?() }
        }

        func close() {}
    }
}
