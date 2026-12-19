#if os(iOS)
import CmuxMobileDesign
import SwiftUI

/// What a browser tab's card on this iPhone says and offers, from why the page is empty: its
/// symbol, a short title that says what happened, one sentence that says where (the Mac named
/// once), and the action that helps most first. A pure function of the problem, so each
/// reason's words are checked in tests (`NativeBrowserProblemCopyTests`).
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
        let file = problem.url.lastPathComponent
        let card: (symbol: String, title: String, message: String, actions: [Action])
        if let failure = problem.macFile {
            card = Self.macFile(failure, file: file, macName: macName)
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
             String(localized: "\(file) was moved, renamed or deleted on \(macName)."), [.retry, .mirror])
        case .unreadable:
            ("lock.doc", String(localized: "cmux can't open this file"),
             String(localized: "cmux on \(macName) doesn't have permission to read \(file). Mirror the Mac's tab, or give cmux Full Disk Access on the Mac."),
             [.mirror, .retry])
        case .offline:
            // Nothing to mirror without the Mac.
            ("moon.zzz", String(localized: "Mac is offline"),
             String(localized: "\(macName) isn't connected. Wake it and open cmux, then try again."), [.retry])
        case .macOutdated:
            ("arrow.down.circle", String(localized: "Update cmux on the Mac"),
             String(localized: "\(macName) can't send files to this \(CmuxMobileDevice.name) yet. Mirror its tab for now."), [.mirror])
        case .stalled:
            ("hourglass", String(localized: "The Mac stopped responding"),
             String(localized: "\(macName) stopped sending \(file). Check that it's awake, then try again."), [.retry, .mirror])
        case .notText:
            ("doc.text", String(localized: "Can't show this file here"),
             String(localized: "\(file) is too large or isn't text. Mirror the Mac's tab to see it."), [.mirror])
        case .other(let said):
            ("exclamationmark.triangle", String(localized: "Couldn't open this file"),
             said.isEmpty ? String(localized: "Something went wrong reading \(file) from \(macName).") : said, [.retry, .mirror])
        }
    }
}
#endif
