import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

#if os(iOS)
import CmuxMobileDesign

/// T64 (Aziz, 2026-12-07): "the symbol next to the top toast notification is better off being a
/// triangle /!\ as it's simpler and more familiar". Every toast that says something went wrong or
/// can't be done leads with the warning triangle, which VoiceOver reads as "Warning"; a state, a
/// success or a next step keeps its own symbol. These fail if a close notice or a warning toast
/// goes back to an ad-hoc symbol.
@MainActor @Suite(.serialized) struct ToastWarningSymbolTests {
    static let triangle = "exclamationmark.triangle"

    @Test func theWarningIsTheOutlineTriangleReadAsWarning() {
        #expect(ToastSymbol.warning == Self.triangle)
        #expect(CloseNotice.warningSymbol == ToastSymbol.warning, "the model's copy of the name stays the design's")
        #expect(ToastSymbol.warningLabel == "Warning", "VoiceOver reads a word, never the symbol's name")
        #expect(!ToastSymbol.warningLabel.localizedCaseInsensitiveContains("exclamation"))
    }

    /// Tab, workspace, named or not, closed on the Mac, gone, or its program ended, with or without
    /// unsent text: the same triangle, in the model and in the toast's banner state.
    @Test func everyCloseNoticeLeadsWithTheTriangle() {
        for subject in [CloseNotice.Subject.tab, .workspace] {
            for reason in [CloseNotice.Reason.closed(.closed), .closed(.processExited), .gone] {
                for title in ["server", "  "] {
                    for draft in [nil, "npm run deploy"] {
                        let notice = CloseNotice(subject: subject, title: title, macName: "Mac Studio", reason: reason, draft: draft)
                        let what = "\(subject) \(reason) \(title.isEmpty ? "unnamed" : title) draft:\(draft != nil)"
                        #expect(notice.symbol == ToastSymbol.warning, "\(what)")
                        #expect(notice.bannerState.symbol == ToastSymbol.warning, "\(what): the toast draws it")
                        #expect(!notice.bannerState.showsSpinner, "\(what)")
                    }
                }
            }
        }
    }

    /// The connection banner's failures already led with the triangle; its states keep theirs.
    @Test func bannerFailuresWarnAndStatesKeepTheirOwnSymbol() {
        #expect(ConnectionBannerState.failed("Pairing failed").symbol == ToastSymbol.warning)
        #expect(ConnectionBannerState.refreshFailed().symbol == ToastSymbol.warning)
        #expect(ConnectionBannerState.connectionFailed.symbol == ToastSymbol.warning)
        #expect(ConnectionBannerState.offline.symbol == "wifi.slash", "no network: iOS's own glyph")
        #expect(ConnectionBannerState.macOffline("Mac Studio").symbol == "moon.zzz", "the Mac's state, not a warning")
        #expect(ConnectionBannerState.connected.symbol == "checkmark")
    }

    /// The workspace's own toast: a refusal warns; a line that reports what was done or a plain
    /// fact does not, and the next refusal warns again (the symbol never sticks).
    @Test func theWorkspaceToastWarnsOnlyForAProblem() {
        let rig = ClosedUnderYouTests.rig()
        rig.source.show("Connect to Mac Studio first.")
        #expect(rig.source.toastSymbol == ToastSymbol.warning)
        rig.source.show("Moved zsh to cmux.", symbol: ToastSymbol.done)
        #expect(rig.source.toastSymbol == ToastSymbol.done)
        rig.source.show("The splits are already equal.", symbol: ToastSymbol.info)
        #expect(rig.source.toastSymbol == ToastSymbol.info)
        rig.source.show(TabNotice(action: .close(title: "zsh"), macName: "Mac Studio", reason: "busy"))
        #expect(rig.source.toastSymbol == ToastSymbol.warning, "a refusal after a done line warns again")
    }

    // MARK: The sources: no warning toast keeps an ad-hoc symbol

    static var sources: URL {
        URL(fileURLWithPath: CheckoutPath.of(#filePath)).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
    }

    /// The symbols warning toasts used before T64. None may come back as a toast's literal symbol.
    static let retired = ["exclamationmark.circle", "exclamationmark.arrow.circlepath", "exclamationmark.bubble",
                          "wifi.exclamationmark", "xmark.square", "xmark.rectangle"]

    static func swiftFiles() throws -> [(name: String, text: String)] {
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        return try files.map { ($0.path.replacingOccurrences(of: sources.path + "/", with: ""), try String(contentsOf: $0, encoding: .utf8)) }
    }

    @Test func noToastLeadsWithARetiredSymbolOrAnUnsharedTriangle() throws {
        let files = try Self.swiftFiles()
        #expect(files.count > 100, "read the kit's sources (\(files.count))")
        // The app's top toast, a page's notice, the connection banner's own states.
        // `.page(` calls that wrap put `symbol:` on its own line: the last pattern reads it by the
        // arguments that follow it (`spinner:`, `id:`).
        let constructors = [#"CmuxMobileToast\(symbol: "([^"]+)""#, #"\.page\([^\n]*symbol: "([^"]+)""#, #"Self\(symbol: "([^"]+)""#,
                            #"symbol: "([^"]+)",\s*(?:spinner: [^,]+,\s*)?id: ""#]
        var literals: [String] = []
        for file in files {
            for pattern in constructors {
                let regex = try NSRegularExpression(pattern: pattern)
                let range = NSRange(file.text.startIndex..., in: file.text)
                for match in regex.matches(in: file.text, range: range) {
                    guard let symbol = Range(match.range(at: 1), in: file.text).map({ String(file.text[$0]) }) else { continue }
                    literals.append("\(file.name): \(symbol)")
                    #expect(!Self.retired.contains(symbol), "\(file.name): a toast leads with \(symbol); a warning uses ToastSymbol.warning")
                    #expect(symbol != Self.triangle, "\(file.name): name the triangle ToastSymbol.warning, so VoiceOver reads Warning")
                }
            }
        }
        #expect(!literals.isEmpty, "the scan found the toasts' own symbols (desktopcomputer, checkmark, ...)")
    }

    /// The workspace toast's four drawings (the workspace, a pushed page, Panes, the browser sign-in
    /// demo) draw the line's own symbol, through the view that labels the triangle "Warning".
    @Test func theWorkspaceToastsDrawTheLinesSymbol() throws {
        let drawings = ["CmuxMobileWorkspaces/WorkspaceScreen.swift", "CmuxMobileWorkspaces/WorkspaceTabsSource+GroupsScreens.swift",
                        "CmuxMobileWorkspaces/PanesScreen.swift", "CmuxMobileShell/BrowserSignInDemoRoot.swift"]
        for name in drawings {
            let text = try String(contentsOf: Self.sources.appendingPathComponent(name), encoding: .utf8)
            #expect(text.contains("source.toastSymbol)"), "\(name)")
            #expect(!text.contains(#"Image(systemName: "exclamationmark.circle")"#), "\(name)")
        }
        let toasts = try String(contentsOf: Self.sources.appendingPathComponent("CmuxMobileDesign/States.swift"), encoding: .utf8)
        #expect(toasts.components(separatedBy: "ToastSymbolImage(symbol)").count - 1 == 2, "the app's top toast, both shapes")
        let banner = try String(contentsOf: Self.sources.appendingPathComponent("CmuxMobileDesign/ConnectionBanner.swift"), encoding: .utf8)
        #expect(banner.contains("ToastSymbolImage(symbol)"), "the connection banner and every page notice")
    }
}
#endif
