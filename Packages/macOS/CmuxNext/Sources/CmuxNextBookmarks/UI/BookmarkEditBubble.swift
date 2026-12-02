public import AppKit
import CmuxNextBrowser
import CmuxNextDesign
import Observation
import SwiftUI

/// A folder choice in the edit bubble and editor sheets: indented by depth.
public struct BookmarkFolderChoice: Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var depth: Int

    /// Every folder of `tree` under its roots, in tree order.
    public static func all(in tree: BookmarkTree, barTitle: String, otherTitle: String) -> [BookmarkFolderChoice] {
        var result: [BookmarkFolderChoice] = []
        func visit(_ parent: String, depth: Int) {
            for node in tree.children(of: parent) where node.isFolder {
                result.append(BookmarkFolderChoice(id: node.id, title: node.displayTitle, depth: depth))
                visit(node.id, depth: depth + 1)
            }
        }
        result.append(BookmarkFolderChoice(id: BookmarkRoot.bar.rawValue, title: barTitle, depth: 0))
        visit(BookmarkRoot.bar.rawValue, depth: 1)
        result.append(BookmarkFolderChoice(id: BookmarkRoot.other.rawValue, title: otherTitle, depth: 0))
        visit(BookmarkRoot.other.rawValue, depth: 1)
        return result
    }
}

/// The "Bookmark added" / "Edit bookmark" bubble from the omnibar star:
/// Name, Folder, Remove, Done, and More… for the manager. Return or Done
/// saves; Escape or a click outside closes and also saves (edits are kept
/// on close). It is a popup of the shared native host (`NativePopupHost`,
/// hq REUSE.md slice 1): a child panel of the browser window under the star,
/// in the popup style, that takes the keys only while the app is active. It
/// was an `NSPopover`, whose transient behavior breaks while the app is
/// not active (nxdog34) and which drew the system arrow chrome.
@MainActor
public final class BookmarkEditBubble: NSObject {
    public struct Result: Sendable {
        public var title: String
        public var folder: String
    }

    private let popup = NativePopupHost(panel: NativePopupPanel(identifier: "cmux.bookmarks.edit"))
    private let model: BookmarkEditModel
    private var finished = false
    private let onSave: (Result) -> Void
    private let onRemove: () -> Void
    private let onMore: () -> Void
    /// The page's title now (observable): a new bookmark made before the page had a title takes
    /// it when it arrives, unless the name was edited.
    private let pageTitle: (() -> String?)?
    /// The name the bubble filled in last (from the page); a different name is the user's.
    private var filledTitle: String
    /// The open bubble, so a second press on the star closes it.
    public private(set) static var current: BookmarkEditBubble?
    /// The page's icon for Chrome's image well (nil: the globe).
    private let image: NSImage?
    /// Chrome's bubble while the pane draws Chrome's materials (the standard look); nil: cmux's glass form.
    private(set) var chromeView: BookmarkChromeBubbleView?

    public init(isNew: Bool, title: String, folder: String, folders: [BookmarkFolderChoice],
                image: NSImage? = nil, pageTitle: (() -> String?)? = nil,
                onSave: @escaping (Result) -> Void, onRemove: @escaping () -> Void, onMore: @escaping () -> Void) {
        model = BookmarkEditModel(isNew: isNew, title: title, folder: folder, folders: folders)
        self.pageTitle = isNew ? pageTitle : nil
        self.image = image
        filledTitle = title
        self.onSave = onSave
        self.onRemove = onRemove
        self.onMore = onMore
        super.init()
        // A dismiss (click outside, Escape, the app or window going away) keeps the edits.
        popup.onDismiss = { [weak self] in self?.closed() }
    }

    public func show(relativeTo anchor: NSView) {
        BookmarkEditBubble.current?.close()
        guard let window = anchor.window else { return }
        model.onDone = { [weak self] in self?.close() }
        model.onRemove = { [weak self] in
            guard let self else { return }
            finished = true
            onRemove()
            popup.hide()
            closed()
        }
        model.onMore = { [weak self] in
            self?.close()
            self?.onMore()
        }
        popup.panel.adoptThemeScope(of: anchor)
        // A press on the star toggles the bubble: the star closes it, not the click monitor.
        popup.keepsOpen = { [weak anchor] event in
            guard let anchor, event.window === anchor.window else { return false }
            return anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil))
        }
        let shown: Bool
        if anchor.performWithTheme({ ChromeBubbleColors.drawsChrome }), let place = anchor.chromeLocationBubbleAnchor {
            // Chrome's bubble, hung from the omnibox's bottom edge with its right edge 3 pt past the omnibox's.
            let view = BookmarkChromeBubbleView(model: model, image: image)
            popup.panel.adoptPopupStyle(card: view).cornerRadius = ChromeBubbleMetrics.bubbleRadius
            chromeView = view
            shown = popup.show(size: BookmarkChromeBubbleView.Chrome.size, anchor: place, in: window, preferred: .below,
                               trailing: true, makeKey: true) != nil
            if shown { view.focusName() }
        } else {
            // The form's text draws the theme's inks fit to the menu glass, before the first draw (ThemedHostingView).
            let content = ThemedHostingView(rootView: BookmarkEditView(model: model))
            let card = Glass.makeMenuPanel(content: content)
            popup.panel.adoptPopupStyle(card: card)
            let size = content.fittingSize
            let rect = window.convertToScreen(anchor.convert(CmuxPopoverAnchor.rect(in: anchor), to: nil))
            shown = popup.show(size: CGSize(width: ceil(size.width), height: ceil(size.height)), anchor: rect, in: window,
                               preferred: anchor.toolbarPopupSide, trailing: true, makeKey: true) != nil
        }
        if shown {
            BookmarkEditBubble.current = self
            followPageTitle()
        }
    }

    /// While the bubble shows, a page title that arrives (or changes) becomes the name, unless the
    /// user edited the name. The star saves the bookmark at once, often before the page has a title.
    private func followPageTitle() {
        guard let pageTitle, popup.isShown, !finished else { return }
        let title = withObservationTracking { pageTitle() } onChange: { [weak self] in
            Task { @MainActor in self?.followPageTitle() }
        }
        guard let title, !title.isEmpty, title != filledTitle, model.title == filledTitle else { return }
        filledTitle = title
        model.title = title
        chromeView?.showTitle(title)
    }

    public func close() {
        save()
        popup.hide()
        closed()
    }

    public var isShown: Bool { popup.isShown }

    /// The bubble's card on screen (`debug.window_list`, tests).
    public var shownFrame: CGRect? { popup.isShown ? popup.cardFrame : nil }
    /// `debug.bookmarks`: the shown bubble as JSON: its card `frame` (screen points), whether it is Chrome's, the name
    /// and folder it shows, and whether the name field has the keyboard. Nil while none shows.
    public var debugJSON: Data? {
        guard let frame = shownFrame else { return nil }
        let object: [String: Any] = [
            "frame": [frame.minX, frame.minY, frame.width, frame.height], "chrome": chromeView != nil,
            "name": chromeView?.nameBox.field.stringValue ?? model.title,
            "folder": chromeView?.folderBox.selectedTitle ?? model.folders.first { $0.id == model.folder }?.title ?? "",
            "name_focused": chromeView?.nameBox.isEditing ?? false,
        ]
        return try? JSONSerialization.data(withJSONObject: object)
    }

    /// Clicks Remove, Done or Close of Chrome's bubble (`debug.bookmarks press`); nil or another name does nothing.
    public func debugPress(_ name: String?) {
        guard let view = chromeView else { return }
        switch name {
        case "remove": view.removeButton.performClick(nil)
        case "done": view.doneButton.performClick(nil)
        case "close": view.closeButton.performClick(nil)
        default: break
        }
    }

    private func save() {
        guard !finished else { return }
        // Chrome's Name field writes the model on each key; a close takes what it shows.
        if let field = chromeView?.nameBox.field { model.title = field.stringValue }
        finished = true
        onSave(Result(title: model.title, folder: model.folder))
    }

    private func closed() {
        save()
        if BookmarkEditBubble.current === self { BookmarkEditBubble.current = nil }
    }
}
