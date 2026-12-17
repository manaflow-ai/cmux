import Foundation

/// Mention in Chief… on a workspace or a tab (the Mac's `home.messageAbout`): a message to the
/// Chief that starts with a link to it, the way the Mac's Home message box gets a link chip.
/// The link is the Mac's own grammar (`cmux://workspace/<ws_>`, `cmux://tab/<tab_>`), so the
/// Chief opens what it names.
public struct ChiefMessageAbout: Identifiable, Hashable, Sendable {
    /// What the link names, as the menu showed it.
    public var title: String
    public var link: String
    /// The Mac the workspace or tab is on (the Chief there gets the message).
    public var macID: String

    public var id: String { link }

    /// The menus' title for it: it opens Chief with the link in its message box (Aziz,
    /// 2026-12-06: say that it goes to Chief and references the tab there; was "Send Message…").
    public static var menuTitle: String { String(localized: "mobile.workspaces.menu.mentionInChief", defaultValue: "Mention in Chief…", bundle: .module) }

    public init(title: String, link: String, macID: String) {
        self.title = title
        self.link = link
        self.macID = macID
    }

    /// The workspace's link, nil when the Mac's tree did not carry its public id.
    public init?(workspace: Workspace) {
        guard let id = workspace.resourceID, id.hasPrefix("ws_"), Self.isLinkID(id) else { return nil }
        self.init(title: workspace.title, link: "cmux://workspace/\(id)", macID: workspace.macID)
    }

    /// The tab's link, nil when the Mac's tree did not carry its public id.
    public init?(tab: WorkspaceTab, in workspace: Workspace) {
        guard let id = tab.linkIDs?.tab, id.hasPrefix("tab_"), Self.isLinkID(id) else { return nil }
        let title = tab.isAgent ? (tab.task ?? tab.title) : tab.title
        self.init(title: title, link: "cmux://tab/\(id)", macID: workspace.macID)
    }

    /// A public id as the Mac's links spell it: letters, digits and `_` only.
    static func isLinkID(_ id: String) -> Bool {
        !id.isEmpty && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "_" }
    }

    /// The message's start: a Markdown link chip, as the Mac writes it (`HomeMessageRouting.mention`).
    public var mention: String {
        let label = title.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
        return "[\(label.isEmpty ? link : label)](\(link)) "
    }
}

/// Opens the Chief with a message for a workspace or a tab in its message box. The shell sets
/// `compose` (it owns Home and the Chief); the menus offer Mention in Chief… only while it is set.
@MainActor
public final class ChiefMessenger {
    public static let shared = ChiefMessenger()

    public var compose: ((ChiefMessageAbout) -> Void)?

    public init() {}

    public var isAvailable: Bool { compose != nil }

    public func messageAbout(_ subject: ChiefMessageAbout) {
        compose?(subject)
    }

    /// Message Chief (the Mac's Message the Chief from Any App): the Chief's message box
    /// with `text` in it, ready to send. Set by the shell while it is on screen; a request that
    /// comes before (an App Intent opening the app) waits for it, briefly.
    public var composeText: ((String) -> Void)? {
        didSet {
            guard let composeText, let pending = pendingText else { return }
            pendingText = nil
            guard now().timeIntervalSince(pending.at) < Self.pendingWindow else { return }
            composeText(pending.text)
        }
    }

    private var pendingText: (text: String, at: Date)?
    private let now: () -> Date = { Date() }
    static let pendingWindow: TimeInterval = 20

    public func message(text: String?) {
        let text = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let composeText else {
            pendingText = (text, now())
            return
        }
        composeText(text)
    }
}
