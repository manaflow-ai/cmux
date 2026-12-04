import CmuxNextDesign
import WebKit

extension PageWebView {
    /// Marker on the document-start theme script so ``refreshDocumentStartTheme()`` replaces only it
    /// without disturbing other user scripts installed on the controller.
    static let documentStartThemeMarker = "/*cmux-doc-start-theme*/"

    /// Applies this view's theme at document start, right after ``WebTheme/bootstrapScript``, so
    /// the page's first frame already has its colors (no-flicker F1). `applyTheme` reaches a
    /// document only once it finished loading; until then a page painted with no theme, and a
    /// page without its own background painted white. `didFinish` still applies the scope's
    /// current theme, so one that changed since this script was installed wins.
    func installDocumentStartTheme() {
        refreshDocumentStartTheme()
    }

    /// Updates the document-start theme script to match this view's current `ThemeScope` and
    /// `themeSurface`, so a page constructed before joining its workspace never paints `ThemeScope.app`
    /// on its first load or reload. `script`: the current theme's `applyScript` when the caller built it already.
    /// The script installed last is kept: the same theme again (each park and unpark) scans no user scripts.
    func refreshDocumentStartTheme(script: String? = nil) {
        let theme = script ?? themeScripts.applyScript(currentTheme())
        guard theme != documentStartTheme else { return }
        documentStartTheme = theme
        let controller = webView.configuration.userContentController
        let source = Self.documentStartThemeMarker + theme
        let existing = controller.userScripts
        if existing.contains(where: { $0.source == source }) { return }
        let kept = existing.filter { !$0.source.hasPrefix(Self.documentStartThemeMarker) }
        if kept.count != existing.count {
            controller.removeAllUserScripts()
            for script in kept { controller.addUserScript(script) }
        }
        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
    }

    /// Document scripts for Chromium setup, refreshed right before `bridge.startSetUp` so the scope
    /// this view entered while `makePage` ran is baked into the first document.
    func currentChromiumDocumentScripts() -> PageChromiumDocumentScripts {
        refreshDocumentStartTheme()
        return PageChromiumDocumentScripts(controller: webView.configuration.userContentController)
    }
}
