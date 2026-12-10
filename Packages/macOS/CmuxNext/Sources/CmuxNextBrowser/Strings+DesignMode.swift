import Foundation

// Design mode (plans/cmux-next/design-mode-DESIGN.md): a pick's name, the comment bubble's words
// and the notices the browser shows when a pick cannot reach a chat.
extension Strings {
    /// A pick's name, for its chat chip and its Home file: `<number> · <comment>`, or with no comment
    /// `<number> · <tag> · <host>`. The number is its pin's on the page.
    nonisolated static func designModeCardName(number: Int, comment: String, tag: String, host: String) -> String {
        if !comment.isEmpty {
            let short = comment.count > 80 ? String(comment.prefix(79)) + "…" : comment
            let flat = short.replacingOccurrences(of: "\n", with: " ")
            return String(localized: "browser.designMode.pickName", defaultValue: "\(number) · \(flat)", bundle: .localizedModule)
        }
        return host.isEmpty
            ? String(localized: "browser.designMode.pickNameElementNoHost", defaultValue: "\(number) · \(tag)", bundle: .localizedModule)
            : String(localized: "browser.designMode.pickNameElement", defaultValue: "\(number) · \(tag) · \(host)", bundle: .localizedModule)
    }
}

/// Design mode's user-facing notices, for the App layer that routes highlights.
public nonisolated struct BrowserDesignModeStrings: Sendable {
    public init() {}

    /// The browser's notice when no agent chat in its workspace can take a highlight.
    public var noAgentChat: String {
        String(localized: "browser.designMode.noAgentChat",
               defaultValue: "Open an agent chat in this workspace to send design highlights to it.", bundle: .localizedModule)
    }

    /// The comment bubble's placeholder, under a picked element.
    public var commentPlaceholder: String {
        String(localized: "browser.designMode.commentPlaceholder", defaultValue: "Add a comment", bundle: .localizedModule)
    }

    /// The bubble's hint for a new pick: Return adds it.
    public var commentAdd: String {
        String(localized: "browser.designMode.commentAdd", defaultValue: "Return to add", bundle: .localizedModule)
    }

    /// The bubble's hint for an added pick being edited: Return saves it.
    public var commentSave: String {
        String(localized: "browser.designMode.commentSave", defaultValue: "Return to save", bundle: .localizedModule)
    }

    /// The bubble's button that adds a new pick with its comment.
    public var commentAddButton: String {
        String(localized: "browser.designMode.commentAddButton", defaultValue: "Add", bundle: .localizedModule)
    }

    /// The bubble's button that removes an added pick.
    public var commentDelete: String {
        String(localized: "browser.designMode.commentDelete", defaultValue: "Delete", bundle: .localizedModule)
    }

    /// The bubble's button that closes it and keeps the old comment.
    public var commentCancel: String {
        String(localized: "browser.designMode.commentCancel", defaultValue: "Cancel", bundle: .localizedModule)
    }

    /// The bubble's button that saves an edited comment.
    public var commentSaveButton: String {
        String(localized: "browser.designMode.commentSaveButton", defaultValue: "Save", bundle: .localizedModule)
    }

    /// The Annotate Page dock's button for Select (click an element to comment on it).
    public var modeSelect: String {
        String(localized: "browser.designMode.modeSelect", defaultValue: "Select", bundle: .localizedModule)
    }

    /// The dock's button for Region (drag a box on the page).
    public var modeRegion: String {
        String(localized: "browser.designMode.modeRegion", defaultValue: "Region", bundle: .localizedModule)
    }

    /// The dock's button for Draw (a freehand pen).
    public var modeDraw: String {
        String(localized: "browser.designMode.modeDraw", defaultValue: "Draw", bundle: .localizedModule)
    }

    /// The dock's button for Erase (click a pick to take it away).
    public var modeErase: String {
        String(localized: "browser.designMode.modeErase", defaultValue: "Erase", bundle: .localizedModule)
    }

    /// The dock's button for Measure: rulers, guides and box numbers over the page (``BrowserMeasureScript``).
    public var modeMeasure: String {
        String(localized: "browser.designMode.modeMeasure", defaultValue: "Measure", bundle: .localizedModule)
    }

    /// The dock's button that turns Annotate Page off.
    public var dockDone: String {
        String(localized: "browser.designMode.dockDone", defaultValue: "Done", bundle: .localizedModule)
    }

    /// The dock's Send button: every pick goes to the chosen chat, terminal or Chief.
    public var dockSend: String {
        String(localized: "browser.designMode.dockSend", defaultValue: "Send", bundle: .localizedModule)
    }

    /// The tooltip of the caret beside Send, and its menu's heading ("Send to Claude" in Send's tooltip).
    public var dockSendTo: String {
        String(localized: "browser.designMode.dockSendTo", defaultValue: "Send to", bundle: .localizedModule)
    }

    /// The dock's drag handle.
    public var dockMove: String {
        String(localized: "browser.designMode.dockMove", defaultValue: "Move", bundle: .localizedModule)
    }

    /// The dock's count of picks in words ("1 annotation", "3 annotations"), as the markdown viewer's dock.
    public func dockCount(_ count: Int) -> String {
        String(localized: "browser.designMode.dockCount", defaultValue: "\(count) annotations", bundle: .localizedModule)
    }

    /// The count's words for the runtime, which counts as picks come and go: per plural sample its
    /// words with `{n}` for the number; the runtime picks the sample whose plural rule matches.
    public var dockCountForms: [String: String] {
        var forms: [String: String] = [:]
        for sample in [0, 1, 2, 3, 5, 11, 21, 101, 1_000_000] {
            let words = dockCount(sample)
            let digits = String(sample)
            guard words.contains(digits) else { continue }
            forms[digits] = words.replacingOccurrences(of: digits, with: "{n}")
        }
        return forms
    }

    /// The language the dock's words are in, for the runtime's plural rule.
    public var dockLocale: String {
        Bundle.localizedModule.preferredLocalizations.first ?? "en"
    }

    /// The browser's notice when the chosen target could not take the picks.
    public var sendTargetFailed: String {
        String(localized: "browser.designMode.sendTargetFailed", defaultValue: "That pane did not take the annotations", bundle: .localizedModule)
    }

    /// The right-click menu's row that opens the element's comment bubble.
    public var menuComment: String {
        String(localized: "browser.designMode.menuComment", defaultValue: "Comment", bundle: .localizedModule)
    }

    /// The menu's row that copies the element's name, selector and markup.
    public var menuCopy: String {
        String(localized: "browser.designMode.menuCopy", defaultValue: "Copy", bundle: .localizedModule)
    }

    /// The menu's row that copies the element's HTML.
    public var menuCopyHTML: String {
        String(localized: "browser.designMode.menuCopyHTML", defaultValue: "Copy HTML", bundle: .localizedModule)
    }

    /// The menu's row that copies the element's CSS selector.
    public var menuCopySelector: String {
        String(localized: "browser.designMode.menuCopySelector", defaultValue: "Copy Selector", bundle: .localizedModule)
    }

    /// The menu's row that puts the element's picture, framed, on the clipboard (CMUX-2261).
    public var menuPicture: String {
        String(localized: "browser.designMode.menuPicture", defaultValue: "Copy Picture", bundle: .localizedModule)
    }

    /// The menu's row that moves the outline to the element's parent.
    public var menuSelectParent: String {
        String(localized: "browser.designMode.menuSelectParent", defaultValue: "Select Parent", bundle: .localizedModule)
    }

    /// The hover label after an element was copied.
    public var copied: String {
        String(localized: "browser.designMode.copied", defaultValue: "Copied", bundle: .localizedModule)
    }

    /// The bubble's hint when the workspace's agent chat keeps comment threads (`diff-comments-threads-v1`):
    /// Command-Return adds the pick and sends it to the agent at once.
    public var commentSend: String {
        String(localized: "browser.designMode.commentSend", defaultValue: "Command-Return to send to agent", bundle: .localizedModule)
    }

    /// A sent comment's thread card while it is on its way to the chat.
    public var threadSending: String {
        String(localized: "browser.designMode.threadSending", defaultValue: "Sending…", bundle: .localizedModule)
    }

    /// A sent comment's thread card once the chat took it, until the agent replies.
    public var threadSent: String {
        String(localized: "browser.designMode.threadSent", defaultValue: "Sent", bundle: .localizedModule)
    }

    /// The heading of a thread card above the agent's reply.
    public var threadAnswered: String {
        String(localized: "browser.designMode.threadAnswered", defaultValue: "Agent replied", bundle: .localizedModule)
    }

    /// A thread card whose comment was not sent, or whose turn failed.
    public var threadFailed: String {
        String(localized: "browser.designMode.threadFailed", defaultValue: "Not answered", bundle: .localizedModule)
    }

    /// The thread card's button that closes the thread (`diff.comments.delete`) and takes the pick off.
    public var threadResolve: String {
        String(localized: "browser.designMode.threadResolve", defaultValue: "Resolve", bundle: .localizedModule)
    }

    /// The browser's notice when Send to agent failed.
    public var sendFailed: String {
        String(localized: "browser.designMode.sendFailed", defaultValue: "The comment could not be sent to the agent chat.", bundle: .localizedModule)
    }

    /// The browser's notice when the page refused design mode (a script error).
    public var couldNotStart: String {
        String(localized: "browser.designMode.couldNotStart", defaultValue: "Design mode could not start on this page.", bundle: .localizedModule)
    }
}
