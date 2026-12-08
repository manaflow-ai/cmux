import CmuxNextCompat
import CmuxNextDesign
import CmuxNextPages
import Foundation

extension AgentPaneView {
    /// Hands the page `app.language` (nil: System): the page host's ``PageWebView`` takes it
    /// itself; the old host's document gets the same call (``PageWebView/languageScript(_:)``) on
    /// load, on the handshake and on every change, so the chat switches language live.
    func applyLanguage(refresh: Bool = false) {
        if let page {
            page.applyLanguage(refresh: refresh)
            return
        }
        evaluateScript(PageWebView.languageScript(DesignSettings.shared.appLanguage, refresh: refresh))
    }

    /// The old host only: `AppLanguageApplier` pushes every change to the registered pages, which
    /// the page host's ``PageWebView`` is and the old host's web view is not. A language pack that
    /// becomes active (it swaps the bundle that answers this module's strings) refreshes the document's locale
    /// table too: a NIGHTLY's chats restored at launch load before the pack is in, and without it
    /// they stayed in English while Settings, a registered page, switched (`Working for`, `Thinking`,
    /// the composer's placeholder in a Japanese or Chinese app).
    func observeLanguage() {
        guard page == nil else { return }
        // task-owner: this pane (cancelled in close() and deinit); event-driven (Observation).
        languageObservation = Task { [weak self] in
            var last = LanguageFollow()
            for await change in ObservationStream({ LanguageFollow() }) {
                guard let self else { return }
                // The same language read from another bundle: a pack became active (or went away).
                let packChanged = change.code == last.code && change.strings != last.strings
                last = change
                self.applyLanguage(refresh: packChanged)
            }
        }
    }

    /// A pane whose handshake loop stopped past its bound (hostRetry.ts `hostRetryStep`) asks again
    /// when this app's acpmux is back: each lookup that answers (``AcpmuxHost``, any pane's, Settings'
    /// or a restart's) tells every page `acpmux-daemon-answered`. A page still connected or still
    /// asking ignores it (hostRetry.ts `hostWakeAsks`); there is no tick.
    func observeAcpmuxAnswers() {
        guard let answers = model.host.acpmuxAnswers() else { return }
        // task-owner: this pane (cancelled in close() and deinit); event-driven (the host's stream).
        acpmuxAnswerObservation = Task { [weak self] in
            for await _ in answers {
                guard let self else { return }
                self.evaluateScript("window.dispatchEvent(new Event('acpmux-daemon-answered'))")
            }
        }
    }
}

/// What the old host's document follows: the app's language, and the bundle that answers this
/// module's strings in it. ``AppLanguage`` reports a pack activation to Observation like a language
/// change, and the answer moves from the app's bundle to the pack's copy.
private struct LanguageFollow: Equatable, Sendable {
    let code: String?
    let strings: String

    @MainActor init() {
        code = DesignSettings.shared.appLanguage
        strings = Bundle.localizedModule.bundlePath
    }
}
