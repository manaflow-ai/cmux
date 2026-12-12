#if os(iOS)
import CmuxMobileDesign
import SwiftUI

/// Chief's newest turn failed: the app's one top toast says so, the toast every other screen's
/// failure uses ("Couldn't create a workspace on …" with Retry), with Try Again, which sends the
/// message the turn answered again (``ChiefSession/retryFailedTurn()``). It replaced a banner of
/// Chief's own under the header (Aziz, 2026-12-11: use the same toast as everywhere else). The
/// failed reply keeps its sentence in the transcript ("Chief couldn't finish this reply.").
///
/// The toast shows while the conversation is on screen, once per failed turn and visit: it goes
/// after the shared toast's time like any toast with a button, and when the failure no longer
/// stands (tried again, a newer message, Chief gone) or the screen leaves.
struct ChiefFailureToast: ViewModifier {
    let session: ChiefSession
    /// The shell's toast (``EnvironmentValues/cmuxMobileToastSlot``); without a shell, the screen's own.
    @Environment(\.cmuxMobileToastSlot) private var slot
    @State private var own: CmuxMobileToast?
    @State private var posted: Posted?
    @State private var onScreen = false

    private struct Posted: Equatable {
        let failureID: String
        let toastID: UUID
    }

    private var toast: Binding<CmuxMobileToast?> { slot ?? $own }

    func body(content: Content) -> some View {
        content
            .cmuxMobileToast($own)
            .onAppear {
                onScreen = true
                sync()
            }
            .onDisappear {
                onScreen = false
                withdraw()
            }
            .onChange(of: session.failedTurnToRetry?.id) { sync() }
    }

    private func sync() {
        guard onScreen, let failed = session.failedTurnToRetry else { return withdraw() }
        guard posted?.failureID != failed.id else { return }
        let session = session
        let value = CmuxMobileToast(
            symbol: ToastSymbol.warning, text: failed.failure.toastTitle, detail: ChiefTurnFailure.toastDetail,
            // retry-prompt-ok: it sends the person's message to Chief again, a new turn that can run agents; Chief's
            // brain never reruns a failed turn by itself, so sending it again is theirs to choose.
            action: CmuxMobileToast.Action(String(localized: "mobile.chief.failure.tryAgain", defaultValue: "Try Again", bundle: .module)) {
                session.retryFailedTurn()
            })
        toast.wrappedValue = value
        posted = Posted(failureID: failed.id, toastID: value.id)
    }

    /// Takes down this screen's toast, never another one shown since.
    private func withdraw() {
        guard let posted else { return }
        if toast.wrappedValue?.id == posted.toastID { toast.wrappedValue = nil }
        self.posted = nil
    }
}
#endif
