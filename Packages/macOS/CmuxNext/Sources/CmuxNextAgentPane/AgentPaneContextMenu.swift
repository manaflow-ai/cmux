import AppKit
import CmuxNextApps
import CmuxNextDesign
import CmuxNextPages

/// The message and image under the pointer when the agent pane's context menu opened, as the page
/// reports them on `contextmenu` (webviews conversation/messageMenu.ts), before WebKit asks the host
/// for the menu.
struct AgentPaneMessageTarget: Equatable, Sendable {
    /// The transcript row id, used by the rail-owned Pin as chapter seam.
    var rowId: String?
    /// The session that owns the transcript row. Native actions reject a stale menu after a chat switch.
    var sessionId: String?
    /// The message as a person reads it; empty for an image outside a message (the gallery).
    var text: String
    /// An agent reply's Markdown source; nil for a prompt (it is plain text already).
    var markdown: String?
    /// A reply's date and time, already formatted in the pane's language.
    var replyTime: String?
    /// The fork point of the message's turn (its summary's acpmux event); nil when acpmux does not
    /// serve forks or the turn has not ended.
    var forkSeq: Int?
    /// The chat opens a side chat (a fork in a split beside it) through ``forkSeq``.
    var sideChat: Bool
    /// A prompt that was not sent: its row, for Retry.
    var retryRowId: String?
    var sendPromptAgain: AgentPanePromptAgainMenu?
    /// The message's web links and images, for Open Link.
    var links: [URL]
    /// The pointer is on an image the page opens on click.
    var opensImage: Bool
    /// The pointer is on an image (one the page opens, or one I sent): Copy Image, Save Image As…,
    /// Quick Look and Show in Finder act on it.
    var hasImage: Bool
    /// The code block, command, path or link under the pointer (webviews conversation/menuParts.ts).
    var part: AgentPaneMenuPart?
    /// The installed extensions' message actions for this message (`cmux.chat.action/1`), as the
    /// daemon listed them to the page; nil with none, and the menu is as it is without extensions.
    var chatActions: AgentPaneChatActions?
    /// A sent prompt with attachments: where `agentPane.attachmentView` draws them now (`inline` or
    /// `strip`), for the Attachments Inline / Attachments at Top pair; nil on anything else.
    var attachmentView: String?

    init(text: String, rowId: String? = nil, sessionId: String? = nil, markdown: String? = nil, replyTime: String? = nil, forkSeq: Int? = nil, sideChat: Bool = false, retryRowId: String? = nil,
         links: [URL] = [], opensImage: Bool = false, hasImage: Bool? = nil, part: AgentPaneMenuPart? = nil, sendPromptAgain: AgentPanePromptAgainMenu? = nil,
         chatActions: AgentPaneChatActions? = nil) {
        self.rowId = rowId
        self.sessionId = sessionId
        self.text = text
        self.markdown = markdown
        self.replyTime = replyTime
        self.forkSeq = forkSeq
        self.sideChat = sideChat
        self.retryRowId = retryRowId
        self.sendPromptAgain = sendPromptAgain
        self.links = links
        self.opensImage = opensImage
        self.hasImage = hasImage ?? opensImage
        self.part = part
        self.chatActions = chatActions
    }

    /// A prompt (the person's own message) has no Markdown source.
    var isPrompt: Bool { markdown == nil }

    /// The page's report; nil for anything but a message with text, an image or a part (the
    /// pointer was elsewhere).
    init?(report body: Any?) {
        guard let object = body as? [String: Any] else { return nil }
        let text = object["text"] as? String ?? ""
        rowId = (object["rowId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        sessionId = (object["sessionId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        opensImage = (object["openImage"] as? NSNumber)?.boolValue ?? false
        hasImage = opensImage || ((object["image"] as? NSNumber)?.boolValue ?? false)
        part = AgentPaneMenuPart(report: object["part"])
        attachmentView = (object["attachmentView"] as? String).flatMap { $0 == "inline" || $0 == "strip" ? $0 : nil }
        let resend = AgentPanePromptAgainMenu(report: object["sendPromptAgain"])
        sendPromptAgain = resend?.sessionId == sessionId ? resend : nil
        guard !text.isEmpty || hasImage || part != nil || sendPromptAgain != nil else { return nil }
        self.text = text
        markdown = (object["markdown"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        replyTime = (object["replyTime"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        forkSeq = (object["forkSeq"] as? NSNumber).map(\.intValue)
        sideChat = (object["sideChat"] as? NSNumber)?.boolValue ?? false
        retryRowId = (object["retryRowId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        links = (object["links"] as? [Any] ?? []).compactMap { ($0 as? String).flatMap(URL.init(string:)) }.filter(Self.isWebLink)
        chatActions = AgentPaneChatActions(report: object["chatActions"])
    }

    /// An http(s) link with a host and no credentials, the only kind the pane opens outside it.
    static func isWebLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return url.user == nil && url.password == nil && url.host?.isEmpty == false
    }
}

/// The agent pane's native context menu. The pane is app chrome, so WebKit's default menu (Reload,
/// Back, Look Up, Share...) never shows: on an image Open Image, Copy Image, Save Image As…, Quick Look and Show in Finder; the items
/// of the code block, command, path or link under the pointer (``AgentPaneMenuPart``, cx-2lm4);
/// Cut, Copy and Paste where WebKit offers them (Copy on a selection, Cut and Paste in the
/// composer); for the message under the pointer Copy message and Copy message as Markdown,
/// Retry/Edit and Resend, the rail-owned Pin as chapter seam, Fork from Here and Open Link; the
/// chat's menu (Change Background, zoom...) on empty space; and on selected text the combined
/// Copy, Quote in Reply, Attach selection as context, Search the Web and Ask About This rows.
/// One inspect row: Point at Element… starts the UI pointer picker, and while developer tools for
/// cmux pages are on (`developerTools.appPages`) holding Option turns it into Inspect Element, the
/// page's Web Inspector or Chromium DevTools. With only one of the two on, that one shows alone.
@MainActor
enum AgentPaneContextMenu {
    /// WebKit's edit items the pane keeps, in WebKit's order.
    static let editItems: Set<String> = ["WKMenuItemIdentifierCut", "WKMenuItemIdentifierCopy", pasteItem]
    static let pasteItem = "WKMenuItemIdentifierPaste"
    /// WebKit's Look Up, kept on selected text: it shows the definition at the selection.
    static let lookUpItem = "WKMenuItemIdentifierLookUp"
    static let inspectItem = "WKMenuItemIdentifierInspectElement"
    static let copyImageItem = "WKMenuItemIdentifierCopyImage"

    struct Actions {
        var copy: (String) -> Void
        var fork: (Int) -> Void
        var retry: (String) -> Void = { _ in }
        var edit: (String) -> Void = { _ in }
        /// Quote in Reply: the Markdown quote goes after the composer's draft, which it keeps.
        var quoteReply: (String) -> Void = { _ in }
        /// Adds selected transcript text as a composer context chip.
        var attachSelection: (String) -> Void = { _ in }
        var open: (URL) -> Void = { _ in }
        /// A link part's rows (``LinkMenu``): Open in cmux Browser, ..., Copy Link; nil: Open Link and Copy Link.
        var linkItems: ((URL) -> [NSMenuItem])? = nil
        /// A path part's rows after Open (``LinkMenu``); nil (or a nil answer): Copy Path.
        var pathItems: ((String) -> [NSMenuItem]?)? = nil
        /// A chat part's Open on Right: the click's `chat.offer.open` (``AgentPaneOfferOpen``).
        var openSession: ((String, Bool) -> Void)?
        /// A chat part's Go to Chat, nil when no tab shows the chat (``AgentPaneOfferOpen/goTo(_:sender:in:)``).
        var goToSession: ((String, Bool) -> (@MainActor () -> Void)?)?
        /// A chat part's rows after those: the chat's sidebar row menu (``AgentPaneModel/sessionMenuItems``).
        var sessionItems: ((String) -> [NSMenuItem])?
        var search: (String) -> Void = { _ in }
        /// Toggle the rail-owned bookmark for a transcript row.
        var pinChapter: (String, String) -> Void = { _, _ in }
        /// One of the page's own menu actions (`window.cmuxAcpmuxActions`) by name.
        var page: (String, [String: String]) -> Void = { _, _ in }
        /// An extension's message action, picked: `(app, action, message)` (`apps-chat-action`).
        var chatAction: (String, String, AppChatMessage) -> Void = { _, _, _ in }
        /// The web view WebKit's Paste item runs `paste:` on (``AgentPaneDroppedPaths``); nil keeps WebKit's own action.
        var pasteTarget: AnyObject?
        /// The UI pointer picker, offered for every app-owned webview element (Point at Element…).
        var inspectElement: (() -> Void)? = nil
        /// Inspect Element: the page's developer tools (``CmuxNextPages/PageDeveloperTools``). Nil
        /// keeps WebKit's own Inspect Element item, when WebKit offers one.
        var inspectWithDevTools: (() -> Void)?
    }

    /// The selected transcript text the page reported with the menu (it reports a selection only
    /// when the pointer is inside it, never the composer's); nil without one.
    static func selection(report body: Any?) -> String? {
        guard let text = (body as? [String: Any])?["selection"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// The More button the page reported the message from (`popUp`, CSS px in the page's viewport):
    /// the pane opens the message's menu under it. Nil for a right-click's report.
    static func popUpAnchor(report body: Any?) -> CGRect? {
        guard let box = (body as? [String: Any])?["popUp"] as? [String: Any] else { return nil }
        let edge = { (key: String) in (box[key] as? NSNumber)?.doubleValue }
        guard let left = edge("left"), let top = edge("top"), let right = edge("right"), let bottom = edge("bottom") else { return nil }
        return CGRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
    }

    /// The top-leading corner, in screen points (y up), of a menu of `size` opened from the More
    /// button at `button`, 2 pt from it: under the button when the whole menu fits there in the
    /// window's visible part, else above it when it fits there. With room on neither side of the
    /// window, the side where it fits on the screen (below first), else the screen's roomier side:
    /// picked by the window's room, a short window near the screen's top sent it up past the window
    /// and the screen's edge pushed it back down over its button. Past the window on that side it
    /// still stays on the screen, where AppKit would shrink it to a
    /// scroll arrow (Lucas, 2026-11-02: the last reply's menu, just over the composer, hid Open in
    /// Side Chat and the rows after it). Not ``PopupAnchor``: in a window too short for either side
    /// that slides the menu over the button.
    /// - Parameters:
    ///   - button: The button's rect on screen.
    ///   - size: The menu's size (`NSMenu.size`).
    ///   - visible: The screen's visible frame; nil with no screen.
    ///   - window: The window's content rect on screen; nil with no window.
    static func popUpOrigin(button: CGRect, size: CGSize, visible: CGRect?, window: CGRect?) -> CGPoint {
        let gap: CGFloat = 2
        let shown = window.map { visible?.intersection($0) ?? $0 }
        guard let area = shown.flatMap({ $0.isNull ? nil : $0 }) ?? visible else {
            return CGPoint(x: button.minX, y: button.minY - gap)
        }
        let below = button.minY - gap - area.minY, above = area.maxY - button.maxY - gap
        let opensUp: Bool
        if size.height <= below {
            opensUp = false
        } else if size.height <= above {
            opensUp = true
        } else if let visible {
            let screenBelow = button.minY - gap - visible.minY, screenAbove = visible.maxY - button.maxY - gap
            opensUp = size.height > screenBelow && (size.height <= screenAbove || screenAbove > screenBelow)
        } else {
            opensUp = above > below
        }
        var top = opensUp ? button.maxY + gap + size.height : button.minY - gap
        if let visible { top = min(max(top, visible.minY + size.height), visible.maxY) }
        return CGPoint(x: button.minX, y: top)
    }

    /// `text` as a Markdown quote, with a blank line after it for the reply.
    static func quote(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n") + "\n\n"
    }

    /// The symbols of WebKit's items the pane keeps: the catalog's Copy, Paste, Copy Image, Look Up
    /// and Inspect Element symbols (Terminal, BrowserHit and Browser catalogs).
    static let webKitSymbols: [String: String] = [
        "WKMenuItemIdentifierCut": "scissors", "WKMenuItemIdentifierCopy": "doc.on.doc", "WKMenuItemIdentifierPaste": "doc.on.clipboard",
        copyImageItem: "doc.on.doc", lookUpItem: "character.book.closed", inspectItem: "cursorarrow.rays",
    ]

    /// A row's SF Symbol as a template image, as the action registry's menus draw theirs.
    static func icon(_ symbol: String) -> NSImage? {
        NSImage.menuSymbol(symbol)
    }

    /// WebKit's own item (Cut, Copy, Look Up...): its target forgets the menu once WebKit's popUp
    /// returns, so it must run as the menu closes, as a native row does.
    static func isWebKitItem(_ item: NSMenuItem) -> Bool {
        item.identifier?.rawValue.hasPrefix("WKMenuItemIdentifier") == true
    }

    /// Replaces WebKit's items in `menu` with the pane's, in groups split by separators. With a
    /// `scope` (the pane's), the menu opens in its light or dark look (`NSMenu.themeRows(in:)`): a
    /// standard macOS menu, each row with its icon.
    static func rebuild(_ menu: NSMenu, target: AgentPaneMessageTarget?, selection: String? = nil, devTools: Bool,
                        chatMenu: [NSMenuItem] = [], scope: ThemeScope? = nil, actions: Actions) {
        fill(menu, target: target, selection: selection, devTools: devTools, chatMenu: chatMenu, actions: actions)
        if let scope { menu.themeRows(in: scope) { isWebKitItem($0) } }
    }

    private static func fill(_ menu: NSMenu, target: AgentPaneMessageTarget?, selection: String?, devTools: Bool,
                             chatMenu: [NSMenuItem], actions: Actions) {
        let edits = menu.items.filter { editItems.contains($0.identifier?.rawValue ?? "") }
        // WebKit's Paste item pastes in the web process, past the view's `paste:`: it goes through the
        // view instead, which records the pasteboard's files first, as Cmd-V does. It keeps the
        // enabled state WebKit gave it (or the view validates it, as it does Edit > Paste).
        if let target = actions.pasteTarget, let paste = edits.first(where: { $0.identifier?.rawValue == pasteItem }) {
            paste.target = target
            paste.action = #selector(NSText.paste(_:))
        }
        // "Why is there an Inspect Element AND a Inspect UI [Element]?" (Leo, 2026-11-09): the menu
        // shows one inspect row. The UI pointer picker (Point at Element…) is the visible row, and
        // developer tools (Inspect Element, Lawrence, 2026-11-07) are its Option alternate, so they
        // stay one key away. Either shows alone while the other is off.
        let webKitInspect = devTools && actions.inspectWithDevTools == nil ? menu.items.first { $0.identifier?.rawValue == inspectItem } : nil
        let devToolsRow = devTools ? actions.inspectWithDevTools.map { handler in
            let item = AgentPaneMenuAction.item(PageDeveloperTools.title, symbol: "cursorarrow.rays", handler: handler)
            item.identifier = PageDeveloperTools.itemIdentifier
            return item
        } : nil
        let inspect = devToolsRow ?? webKitInspect
        let inspectElement = actions.inspectElement.map {
            AgentPaneMenuAction.item(AgentPaneMenuStrings.pointAtElement, symbol: "scope", handler: $0)
        }
        let inspectors = inspectRows(picker: inspectElement, devTools: inspect)
        let lookUp = menu.items.first { $0.identifier?.rawValue == lookUpItem }
        let copyImage = menu.items.first { $0.identifier?.rawValue == copyImageItem }
        for item in edits + [webKitInspect, lookUp, copyImage].compactMap({ $0 }) where item.image == nil {
            item.image = webKitSymbols[item.identifier?.rawValue ?? ""].flatMap(icon)
        }
        menu.removeAllItems()
        var image: [NSMenuItem] = []
        if target?.hasImage == true {
            // The page sends the image to the host, which acts on a named copy (AgentPaneImageCopies+Menu):
            // Copy Image puts the file and its bytes on the pasteboard, on Chromium and WebKit alike. It
            // is the image's first row, before Open Image, as on a composer attachment (Leo, 2026-11-27:
            // "i need to be able to copy images that i pasted").
            image.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.copyImage, symbol: "doc.on.doc") { actions.page("chat.menu.copyImage", [:]) })
        }
        if target?.opensImage == true {
            image.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.openImage, symbol: "photo.on.rectangle") { actions.page("chat.menu.openImage", [:]) })
        }
        if target?.hasImage == true {
            image.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.saveImageAs, symbol: "square.and.arrow.down") { actions.page("chat.menu.saveImage", [:]) })
            image.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.quickLook, symbol: "eye") { actions.page("chat.menu.quickLookImage", [:]) })
            image.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.showInFinder, symbol: "macwindow") { actions.page("chat.menu.revealImage", [:]) })
        } else if let copyImage {
            image.append(copyImage)
        }
        // A chat part's rows lead (Open on Right, Go to Chat), then that chat's sidebar row rows in their
        // own group, then the rest of the part (an agent link's link rows).
        let session = target?.part?.session
        let chatPart = session.map { AgentPaneMenuPart(session: $0, sender: target?.part?.sender ?? false) }
        var otherPart = target?.part
        otherPart?.session = nil
        let items = { (part: AgentPaneMenuPart?) in
            part?.items(copy: actions.copy, openPath: { actions.page("chat.menu.openPath", ["path": $0]) }, open: actions.open,
                        linkItems: actions.linkItems, pathItems: actions.pathItems,
                        openSession: actions.openSession, goToSession: actions.goToSession) ?? []
        }
        let opens = items(chatPart)
        let row = session.flatMap { actions.sessionItems?($0) } ?? []
        let part = items(otherPart)
        var copies = edits
        var selectionActions: [NSMenuItem] = []
        var message: [NSMenuItem] = []
        var links: [NSMenuItem] = []
        var attachments: [NSMenuItem] = []
        if let selection {
            let quote = Self.quote(selection)
            selectionActions.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.quoteInReply, symbol: "text.quote") {
                actions.quoteReply(quote)
            })
            selectionActions.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.attachSelectionAsContext, symbol: "paperclip") {
                actions.attachSelection(selection)
            })
        }
        if let target, !target.text.isEmpty {
            if let markdown = target.markdown {
                copies.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.copyMessage, symbol: "doc.plaintext") { actions.copy(target.text) })
                copies.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.copyMessageAsMarkdown, symbol: "doc.on.doc") { actions.copy(markdown) })
            } else {
                copies.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.copyMessage, symbol: "doc.on.doc") { actions.copy(target.text) })
                if target.isPrompt {
                    // Prompts are already their Markdown source; keep the distinction from the
                    // rendered copy without changing isPrompt (which drives Edit and Resend).
                    copies.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.copyMessageAsMarkdown, symbol: "doc.on.doc") {
                        actions.copy(target.text)
                    })
                }
            }
            // Quote in Reply without selecting first (u18673): the whole message, as the reader sees it in Markdown,
            // appended to the draft like the selection's Quote in Reply, never Edit and Resend's replace.
            // With a selection, the selection's Quote in Reply stands for the message's.
            if selection == nil {
                let quoted = Self.quote(target.markdown ?? target.text)
                message.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.quoteInReply, symbol: "text.quote") { actions.quoteReply(quoted) })
            }
            if let row = target.retryRowId {
                // retry-prompt-ok: re-sends a model turn (a paid request)
                message.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.retry, symbol: "arrow.clockwise") { actions.retry(row) })
            }
            if target.isPrompt {
                message.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.editAndResend, symbol: "pencil") { actions.edit(target.text) })
            }
            if let view = target.attachmentView {
                // Where a sent prompt's attachments draw: the same `agentPane.attachmentView` as
                // Settings' Attachment View and the composer's right-click (Leo, 2026-11-27: "it should
                // be toggleable one or the other"). The page writes it, so every bubble redraws.
                attachments = Self.attachmentViewRows(view) { actions.page("chat.menu.attachmentView", ["view": $0]) }
            }
            if let rowId = target.rowId, let sessionId = target.sessionId {
                // The rail owns bookmark state; this callback is the menu's explicit seam.
                message.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.pinAsChapter, symbol: "bookmark") {
                    actions.pinChapter(rowId, sessionId)
                })
            }
            if let seq = target.forkSeq {
                message.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.forkFromHere, symbol: "arrow.branch") { actions.fork(seq) })
                // The chat menu's New side chat, through this turn (the page's `chat.side`).
                if target.sideChat {
                    message.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.openInSideChat, symbol: "sidebar.right") {
                        actions.page("chat.side", ["throughSeq": String(seq)])
                    })
                }
            }
            if let seq = target.forkSeq {
                message.append(AgentForkMenu.item { destination in
                    actions.page("chat.fork", ["throughSeq": String(seq), "placement": destination.rawValue])
                })
            }
            // On a link, the part's Open Link stands for the message's.
            links = target.part?.link == nil ? linkItems(target.links, open: actions.open) : []
        }
        if selection == nil, let resend = target?.sendPromptAgain {
            message += resend.items(page: actions.page)
        }
        // The installed extensions' rows for this message, in their own group after the message's.
        let extensions = target.flatMap { $0.text.isEmpty ? nil : $0.chatActions?.items(run: actions.chatAction) } ?? []
        // A reply's menu opens on its non-interactive date and time header (not a selection's).
        let header: [NSMenuItem]
        if target?.markdown != nil, let time = target?.replyTime {
            header = [AgentPaneMenuTimeHeader.item(time)]
        } else {
            header = []
        }
        if let selection {
            // Keep selected-text actions at the end of the native menu, with Ask About This last.
            // Look Up remains WebKit-owned but precedes the app's web search rows.
            var find = lookUp.map { [$0] } ?? []
            find.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.searchTheWeb, symbol: "magnifyingglass") {
                actions.search(selection)
            })
            find.append(AgentPaneMenuAction.item(AgentPaneMenuStrings.askAboutThis, symbol: "questionmark.bubble") {
                actions.edit(Self.quote(selection) + AgentPaneMenuStrings.askAboutThisPrompt)
            })
            add([image, opens, row, part, copies, selectionActions, message, extensions, links, attachments, inspectors, find], to: menu)
            return
        }
        // Empty space (no message, no image, nothing to edit) gets the chat's own menu, its sections kept.
        let chat = target == nil && edits.isEmpty && image.isEmpty ? chatMenu.filter { $0.menu == nil } : []
        add([header, image, opens, row, part, copies, message, extensions, links, attachments, chat, inspectors], to: menu)
    }

    /// Attachments Inline and Attachments at Top, the one in use checked (`view`: `inline` or `strip`).
    static func attachmentViewRows(_ view: String, pick: @escaping (String) -> Void) -> [NSMenuItem] {
        let inline = AgentPaneMenuAction.item(AgentPaneMenuStrings.attachmentsInline, symbol: "text.below.photo") { pick("inline") }
        inline.state = view == "inline" ? .on : .off
        let top = AgentPaneMenuAction.item(AgentPaneMenuStrings.attachmentsAtTop, symbol: "photo.on.rectangle.angled") { pick("strip") }
        top.state = view == "strip" ? .on : .off
        return [inline, top]
    }

    /// Adds the non-empty groups, split by separators.
    /// The inspect group: the picker row, then developer tools as its Option alternate (one visible
    /// row); either alone while the other is off.
    static func inspectRows(picker: NSMenuItem?, devTools: NSMenuItem?) -> [NSMenuItem] {
        guard let picker, let devTools else { return [picker, devTools].compactMap { $0 } }
        picker.keyEquivalentModifierMask = []
        devTools.keyEquivalent = picker.keyEquivalent
        devTools.keyEquivalentModifierMask = .option
        devTools.isAlternate = true
        return [picker, devTools]
    }

    private static func add(_ groups: [[NSMenuItem]], to menu: NSMenu) {
        for group in groups where !group.isEmpty {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            group.forEach(menu.addItem)
        }
    }

    /// Open Link for one link; Open Links with each link in a submenu for several.
    private static func linkItems(_ links: [URL], open: @escaping (URL) -> Void) -> [NSMenuItem] {
        guard let first = links.first else { return [] }
        if links.count == 1 { return [AgentPaneMenuAction.item(AgentPaneMenuStrings.openLink, symbol: "arrow.up.right.square") { open(first) }] }
        let parent = NSMenuItem(title: AgentPaneMenuStrings.openLinks, action: nil, keyEquivalent: "")
        parent.image = icon("arrow.up.right.square")
        let submenu = NSMenu(title: parent.title)
        for link in links {
            let item = AgentPaneMenuAction.item(linkTitle(link), symbol: "link") { open(link) }
            item.toolTip = link.absoluteString // tooltip-native-allow: NSMenuItem (AgentPaneMenuAction.item)
            submenu.addItem(item)
        }
        parent.submenu = submenu
        return [parent]
    }

    /// A link as its address without `http(s)://` (port, query and fragment kept, so two links stay
    /// apart), cut in the middle past 60 characters; the full address is the item's tooltip.
    static func linkTitle(_ link: URL) -> String {
        let limit = 60
        let address = link.absoluteString
        let web = link.scheme == "http" || link.scheme == "https"
        let bare = web ? String(address.drop(while: { $0 != ":" }).dropFirst(3)) : address
        guard bare.count > limit else { return bare }
        let tail = limit / 3
        return String(bare.prefix(limit - tail - 1)) + "…" + String(bare.suffix(tail))
    }
}

/// The context menu's item titles.
enum AgentPaneMenuStrings {
    /// The UI pointer picker's row; holding Option shows developer tools' Inspect Element instead.
    static var pointAtElement: String {
        String(localized: "agentPane.menu.pointAtElement", defaultValue: "Point at Element…", bundle: .localizedModule)
    }

    static var attachmentsInline: String {
        String(localized: "agentPane.menu.attachmentsInline", defaultValue: "Attachments Inline", bundle: .localizedModule)
    }

    static var attachmentsAtTop: String {
        String(localized: "agentPane.menu.attachmentsAtTop", defaultValue: "Attachments at Top", bundle: .localizedModule)
    }

    static var openImage: String {
        String(localized: "agentPane.menu.openImage", defaultValue: "Open Image", bundle: .localizedModule)
    }

    static var copyFile: String {
        String(localized: "agentPane.menu.copyFile", defaultValue: "Copy", bundle: .localizedModule)
    }

    static var saveAs: String {
        String(localized: "agentPane.menu.saveAs", defaultValue: "Save As…", bundle: .localizedModule)
    }

    static var copyImage: String {
        String(localized: "agentPane.menu.copyImage", defaultValue: "Copy Image", bundle: .localizedModule)
    }

    static var saveImageAs: String {
        String(localized: "agentPane.menu.saveImageAs", defaultValue: "Save Image As…", bundle: .localizedModule)
    }

    static var quickLook: String {
        String(localized: "agentPane.menu.quickLook", defaultValue: "Quick Look", bundle: .localizedModule)
    }

    static var showInFinder: String {
        String(localized: "agentPane.menu.showInFinder", defaultValue: "Show in Finder", bundle: .localizedModule)
    }

    static var copyMessage: String {
        String(localized: "agentPane.menu.copyMessage", defaultValue: "Copy message", bundle: .localizedModule)
    }

    static var copyMessageAsMarkdown: String {
        String(localized: "agentPane.menu.copyMessageAsMarkdown", defaultValue: "Copy message as Markdown", bundle: .localizedModule)
    }

    /// Compatibility for callers that still refer to the old plain-text key.
    static var copyAsPlainText: String {
        copyMessage
    }

    static var retry: String {
        // retry-prompt-ok: re-sends a model turn (a paid request)
        String(localized: "agentPane.menu.retry", defaultValue: "Retry", bundle: .localizedModule)
    }

    static var editAndResend: String {
        String(localized: "agentPane.menu.editAndResend", defaultValue: "Edit and Resend", bundle: .localizedModule)
    }

    static var openLink: String {
        String(localized: "agentPane.menu.openLink", defaultValue: "Open Link", bundle: .localizedModule)
    }

    static var copyLink: String {
        String(localized: "agentPane.menu.copyLink", defaultValue: "Copy Link", bundle: .localizedModule)
    }

    static var copyCode: String {
        String(localized: "agentPane.menu.copyCode", defaultValue: "Copy Code", bundle: .localizedModule)
    }

    static var copyCommand: String {
        String(localized: "agentPane.menu.copyCommand", defaultValue: "Copy Command", bundle: .localizedModule)
    }

    static var copyOutput: String {
        String(localized: "agentPane.menu.copyOutput", defaultValue: "Copy Output", bundle: .localizedModule)
    }

    static var open: String {
        String(localized: "agentPane.menu.open", defaultValue: "Open", bundle: .localizedModule)
    }

    static var copyPath: String {
        String(localized: "agentPane.menu.copyPath", defaultValue: "Copy Path", bundle: .localizedModule)
    }

    static var openLinks: String {
        String(localized: "agentPane.menu.openLinks", defaultValue: "Open Links", bundle: .localizedModule)
    }

    static var quoteInReply: String {
        String(localized: "agentPane.menu.quoteInReply", defaultValue: "Quote in Reply", bundle: .localizedModule)
    }

    static var attachSelectionAsContext: String {
        String(localized: "agentPane.menu.attachSelectionAsContext", defaultValue: "Attach selection as context", bundle: .localizedModule)
    }

    static var askAboutThis: String {
        String(localized: "agentPane.menu.askAboutThis", defaultValue: "Ask About This", bundle: .localizedModule)
    }

    /// What Ask About This writes under the quote, for the person to send or change.
    static var askAboutThisPrompt: String {
        String(localized: "agentPane.menu.askAboutThis.prompt", defaultValue: "Explain this.", bundle: .localizedModule)
    }

    static var searchTheWeb: String {
        String(localized: "agentPane.menu.searchTheWeb", defaultValue: "Search the Web", bundle: .localizedModule)
    }

    static var pinAsChapter: String {
        String(localized: "agentPane.menu.pinAsChapter", defaultValue: "Pin as chapter", bundle: .localizedModule)
    }

    static var forkFromHere: String {
        String(localized: "agentPane.menu.forkFromHere", defaultValue: "Fork from Here", bundle: .localizedModule)
    }

    static var openInSideChat: String {
        String(localized: "agentPane.menu.openInSideChat", defaultValue: "Open in Side Chat", bundle: .localizedModule)
    }

    static var openOnRight: String {
        String(localized: "agentPane.menu.openOnRight", defaultValue: "Open on Right", bundle: .localizedModule)
    }

    static var goToChat: String {
        String(localized: "agentPane.menu.goToChat", defaultValue: "Go to Chat", bundle: .localizedModule)
    }
}
