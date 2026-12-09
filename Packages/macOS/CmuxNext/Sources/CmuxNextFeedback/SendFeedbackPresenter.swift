public import AppKit
public import CmuxNextActions
import CmuxNextDesign

/// Shows the Send Feedback composer centered over a window with a scrim (the app host without one), one at a
/// time; Cancel, Done and Escape close it. The App makes one for `sendFeedback` and passes its active window.
@MainActor
public final class SendFeedbackPresenter {
    /// The composer on screen, if any.
    public private(set) weak var shown: SendFeedbackView?
    private let window: @MainActor () -> NSWindow?
    private let defaultEmail: @MainActor () -> String?

    public init(window: @escaping @MainActor () -> NSWindow?,
                defaultEmail: @escaping @MainActor () -> String? = { nil }) {
        self.window = window
        self.defaultEmail = defaultEmail
    }

    /// `sendFeedback`'s effect: shows the composer on this turn.
    public func effect(_ invocation: ActionInvocation) -> ActionEffect {
        present(allowsViewChange: invocation.allowsViewChange)
        return .done
    }

    /// Shows the composer, or gives the keyboard back to the one already shown. A run that may not change
    /// the view (automation without `focus`) shows nothing: the composer takes the keyboard.
    public func present(allowsViewChange: Bool) {
        guard allowsViewChange else { return }
        if let shown {
            shown.focusFirstField()
            return
        }
        let host = window().map(WindowOverlayHost.host(for:)) ?? WindowOverlayHost.appHost()
        let view = SendFeedbackView(defaultEmail: defaultEmail())
        let handle = host.present(view, options: .dialog())
        view.onClose = { [weak handle] in handle?.dismiss() }
        handle.onDismiss = { [weak self] in self?.shown = nil }
        shown = view
        view.focusFirstField()
    }
}
