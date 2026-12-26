#if os(iOS)
import CmuxMobileDesign
import SwiftUI

/// What a browser tab's card on this iPhone says and offers, from why the page is empty: its
/// symbol, a short title that says what happened, one sentence that says where and what to do
/// (the Mac named once), and the action that helps most first. A Mac file's card asks nothing to
/// retry: the page reads the file again by itself while the card shows
/// (`NativeBrowserPage.autoRetryDelay`). A pure function of the problem, so each reason's words
/// are checked in tests (`NativeBrowserProblemCopyTests`).
@MainActor
struct NativeBrowserProblemCopy: Equatable {
    var symbol: String
    var title: String
    var message: String
    var primary: Action?
    var secondary: Action?

    enum Action: Equatable {
        case retry, mirror

        var title: LocalizedStringKey {
            switch self {
            // retry-prompt-ok: only a page of the web (a dev server the person starts, a network that comes back); a Mac file's card retries by itself
            case .retry: "Try Again"
            case .mirror: "Mirror from Mac"
            }
        }

        var identifier: String {
            switch self {
            case .retry: "browser.native.retry"
            case .mirror: "browser.native.mirror"
            }
        }
    }

    /// The card for `problem`. `canMirror`: linked to the Mac, so Mirror from Mac can work; when
    /// it can't, the other action takes the capsule.
    init(_ problem: BrowserTabModel.Problem, macName: String, canMirror: Bool) {
        let card: (symbol: String, title: String, message: String, actions: [Action])
        if let failure = problem.macFile {
            card = Self.macFile(failure, file: problem.url.lastPathComponent, macName: macName)
        } else {
            let label = WorkspaceTabsSource.addressLabel(problem.url)
            // A page only the Mac opens, or one iOS refuses (plain http): no Try Again.
            card = (NativeBrowserPage.symbol(problem), NativeBrowserPage.title(problem, label: label, macName: macName),
                    NativeBrowserPage.detail(problem, macName: macName),
                    problem.isMacOnly || problem.isInsecure ? [.mirror] : [.retry, .mirror])
        }
        self.init(symbol: card.symbol, title: card.title, message: card.message, actions: card.actions, canMirror: canMirror)
    }

    /// The card while the phone reads the Mac's file.
    static func loading(file: URL, macName: String, canMirror: Bool) -> Self {
        Self(symbol: "doc.text", title: String(localized: "Opening \(file.lastPathComponent)"),
             message: String(localized: "From \(macName)"), actions: [.mirror], canMirror: canMirror, loading: true)
    }

    private init(symbol: String, title: String, message: String, actions: [Action], canMirror: Bool, loading: Bool = false) {
        self.symbol = symbol
        self.title = title
        self.message = message
        let shown = actions.filter { $0 != .mirror || canMirror }
        // Loading: nothing to try again yet; Mirror from Mac is the way out, as a text button.
        if loading {
            primary = nil
            secondary = shown.first
        } else {
            primary = shown.first
            secondary = shown.dropFirst().first
        }
    }

    private static func macFile(_ failure: MacFileFailure, file: String, macName: String)
        -> (symbol: String, title: String, message: String, actions: [Action]) {
        switch failure {
        case .missing:
            ("doc.questionmark", String(localized: "File not found"),
             String(localized: "\(file) was moved, renamed or deleted on \(macName). It opens here if it comes back."), [.mirror])
        case .unreadable:
            ("lock.doc", String(localized: "cmux can't open this file"),
             String(localized: "cmux on \(macName) doesn't have permission to read \(file). Give cmux Full Disk Access on the Mac, or mirror the Mac's tab."),
             [.mirror])
        case .privacy(let said):
            ("lock.doc", String(localized: "macOS is protecting this file"),
             said.isEmpty
                ? String(localized: "Allow cmux to access this folder on \(macName) in System Settings › Privacy & Security, or mirror the Mac's tab.")
                : sentence(said, macName: macName),
             [.mirror])
        case .notShared:
            ("folder.badge.questionmark", String(localized: "This file isn't shared"),
             String(localized: "\(file) is outside the folders \(macName) shares with this \(CmuxMobileDevice.name). Mirror the Mac's tab to see it."),
             [.mirror])
        case .offline:
            // Nothing to mirror without the Mac.
            ("moon.zzz", String(localized: "Mac is offline"),
             String(localized: "Wake \(macName) and open cmux. \(file) opens here when it's back."), [])
        case .macOutdated:
            ("arrow.down.circle", String(localized: "Update cmux on the Mac"),
             String(localized: "\(macName) can't send files to this \(CmuxMobileDevice.name) yet. Mirror its tab for now."), [.mirror])
        case .stalled:
            ("hourglass", String(localized: "The Mac stopped responding"),
             String(localized: "\(macName) stopped sending \(file). It opens here once the Mac answers."), [.mirror])
        case .other(let said):
            ("exclamationmark.triangle", String(localized: "Couldn't open this file"),
             said.isEmpty ? String(localized: "Something went wrong reading \(file) from \(macName).") : sentence(said, macName: macName),
             [.mirror])
        }
    }

    /// The Mac's own words as one sentence of the card: "this Mac" is the Mac's name, a capital
    /// first letter (not "macOS"), and a full stop.
    static func sentence(_ said: String, macName: String) -> String {
        var text = said.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "this Mac", with: macName)
            .replacingOccurrences(of: " > ", with: " › ")
        if let first = text.first, first.isLowercase, !text.hasPrefix("macOS") {
            text = first.uppercased() + text.dropFirst()
        }
        if let last = text.last, !".!?".contains(last) { text += "." }
        return text
    }
}
#endif
