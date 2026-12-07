import CmuxNextDesign
import CmuxNextErrorJournal
import WebKit

extension PageWebView {
    /// Marker on the document-start theme script so ``refreshDocumentStartTheme()`` replaces only it
    /// without disturbing other user scripts installed on the controller.
    static let documentStartThemeMarker = "/*cmux-doc-start-theme*/"
    /// Marker on the document-start initial script (e.g. `window.__cmuxNewTabContext`) so
    /// ``refreshInitialDocumentScript()`` replaces only it on WebKit and avoids duplicating it in Chromium.
    static let documentStartInitialMarker = "/*cmux-doc-start-initial*/"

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
    /// on its first load or reload.
    func refreshDocumentStartTheme() {
        guard let loadedWebView = webViewIfLoaded else { return }
        replaceMarkedUserScript(Self.documentStartThemeMarker,
                                source: Self.documentStartThemeMarker + currentTheme().applyScript,
                                on: loadedWebView.configuration.userContentController)
    }

    /// Installs or updates ``initialDocumentScript`` on WebKit's user content controller so WebKit
    /// cold loads and reloads also receive synchronous document-start context (e.g. `#nt-boot`).
    func refreshInitialDocumentScript() {
        guard let loadedWebView = webViewIfLoaded else { return }
        let extra = initialDocumentScript?()
        let marked = extra.flatMap { $0.isEmpty ? nil : Self.documentStartInitialMarker + $0 }
        replaceMarkedUserScript(Self.documentStartInitialMarker, source: marked,
                                on: loadedWebView.configuration.userContentController)
    }

    private func replaceMarkedUserScript(_ marker: String, source: String?, on controller: WKUserContentController) {
        let existing = controller.userScripts
        if let source, existing.contains(where: { $0.source == source }) { return }
        let kept = existing.filter { !$0.source.hasPrefix(marker) }
        if kept.count != existing.count {
            controller.removeAllUserScripts()
            for script in kept { controller.addUserScript(script) }
        }
        if let source {
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
    }

    /// Document scripts for Chromium setup, refreshed right before `bridge.startSetUp` so the scope
    /// this view entered while `makePage` ran is baked into the first document. When no WebKit view
    /// has been materialized yet, builds the identical script list directly without allocating a
    /// `WKWebViewConfiguration` or `WKUserContentController`.
    func currentChromiumDocumentScripts() -> PageChromiumDocumentScripts {
        var scripts: PageChromiumDocumentScripts
        if let loadedWebView = webViewIfLoaded {
            refreshDocumentStartTheme()
            let filtered = loadedWebView.configuration.userContentController.userScripts.filter {
                $0.source != PageAccessibilityPress.script && !$0.source.hasPrefix(Self.documentStartInitialMarker)
            }.map { ($0.source, $0.injectionTime == .atDocumentEnd, $0.isForMainFrameOnly) }
            scripts = PageChromiumDocumentScripts(scripts: filtered)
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
            let wrapped = PageChromiumDocumentScripts.chromiumSource((extra, false, true))
            scripts = PageChromiumDocumentScripts(sources: scripts.sources + [wrapped])
        }
        return scripts
    }
}
