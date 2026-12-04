import CmuxNextDesign
import CmuxNextErrorJournal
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
        guard let loadedWebView = webViewIfLoaded else { return } // no WebKit view yet: the view installs it when it is made
        let theme = script ?? themeScripts.applyScript(currentTheme())
        guard theme != documentStartTheme else { return }
        documentStartTheme = theme
        let controller = loadedWebView.configuration.userContentController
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
    /// this view entered while `makePage` ran is baked into the first document. When no WebKit view
    /// has been materialized yet, builds the identical script list directly without allocating a
    /// `WKWebViewConfiguration` or `WKUserContentController`.
    func currentChromiumDocumentScripts() -> PageChromiumDocumentScripts {
        var scripts: PageChromiumDocumentScripts
        if let loadedWebView = webViewIfLoaded {
            refreshDocumentStartTheme()
            scripts = PageChromiumDocumentScripts(controller: loadedWebView.configuration.userContentController)
        } else {
            var entries: [(source: String, atDocumentEnd: Bool, mainFrameOnly: Bool)] = [
                (PageInputReadiness.script, false, true),
                (WebTheme.bootstrapScript, false, true),
            ]
            var attributes = storedDocumentAttributes
            if attributes["scrollers"] == nil { attributes["scrollers"] = SystemScrollers.pageValue }
            if let attrScript = Self.attributesScript(attributes) {
                entries.append((attrScript, false, true))
            }
            entries.append((ConsoleErrorCapture.script, false, true))
            entries.append((PagePaintProbe.script, true, true))
            if descriptor.servesHostOps {
                entries.append((PageTitleRowPress.script, false, true))
            }
            entries.append((Self.documentStartThemeMarker + currentTheme().applyScript, false, true))
            #if DEBUG
            entries.append(("window.__cmuxHealthInjectAllowed = true;", false, true))
            #endif
            scripts = PageChromiumDocumentScripts(scripts: entries)
        }
        if let extra = initialDocumentScript?(), !extra.isEmpty {
            scripts = PageChromiumDocumentScripts(sources: scripts.sources + [extra])
        }
        return scripts
    }
}
