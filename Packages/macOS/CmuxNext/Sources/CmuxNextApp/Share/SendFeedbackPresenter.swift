import AppKit
import CmuxNextActions
import CmuxNextDesign
import CmuxNextFeedback

/// `sendFeedback` (Help menu, menu bar menu, palette): cmux Classic's Send Feedback composer, centered over the
/// active window with a scrim (the app host without a window). One at a time; Cancel, Done and Escape close it.
@MainActor
enum SendFeedbackPresenter {
    /// The composer on screen, if any.
    private(set) static weak var shown: SendFeedbackView?

    /// Shows the composer, or brings the keyboard back to the one already shown. A run that may not change the
    /// view (automation without `focus`) shows nothing: the composer takes the keyboard.
    static func present(_ services: AppServices) {
        guard ActionRunScope.viewChangeAllowed() else { return }
        if let shown {
            shown.focusFirstField()
            return
        }
        let host = services.windows.active?.window.map(WindowOverlayHost.host(for:)) ?? WindowOverlayHost.appHost()
        let view = SendFeedbackView()
        let handle = host.present(view, options: .dialog())
        view.onClose = { [weak handle] in handle?.dismiss() }
        handle.onDismiss = { shown = nil }
        shown = view
        view.focusFirstField()
    }
}
