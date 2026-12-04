#if os(iOS)
import CmuxMobileDesign
import SwiftUI

/// Engine D of the chat engines bench (`chat.engine` = D): the whole transcript as one TextKit 2
/// document (`EngineDDocument`) in a selectable text view, cards as attachment views.
struct EngineDTranscript: UIViewControllerRepresentable {
    let context: ChatEngineContext

    static func make(_ context: ChatEngineContext) -> AnyView {
        // The controller owns the safe areas and the keyboard, as the current engine's does.
        AnyView(EngineDTranscript(context: context).ignoresSafeArea())
    }

    func makeUIViewController(context _: Context) -> EngineDController {
        let controller = EngineDController(context)
        controller.isEmpty = !self.context.store.hasTurns
        controller.update(store: self.context.store)
        self.context.configureRows(controller.document.context)
        return controller
    }

    func updateUIViewController(_ controller: EngineDController, context _: Context) {
        let engine = self.context
        controller.topInset = engine.topInset
        controller.onUserScroll = engine.onUserScroll
        // Read here so SwiftUI calls update when they change.
        _ = (engine.surface.stackHeight, engine.surface.stackMaxY, engine.surface.composerFocused, engine.surface.showJump)
        controller.isEmpty = !engine.store.hasTurns
        controller.update(store: engine.store)
        engine.configureRows(controller.document.context)
        controller.applyDisplay(ChatDisplayPreferences.shared.settings(for: engine.store.summary))
        controller.applyChatLook(CmuxMobileChatLook.current)
    }
}
#endif
