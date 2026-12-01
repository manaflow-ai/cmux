#if DEBUG
public import AppKit
import SwiftUI

/// DEBUG ONLY: the UI shell's Accounts scene (Prototypes/UiLayerHost `cmux-ui-accounts --shoot DIR --scene
/// accounts-section`, goal auto-ui-preview-under-60s). It draws ``AccountsSectionView`` over
/// ``MockAccountsServices`` (signed in to cmux, a team, Codex and Claude signed in, Gemini expired, Ollama local), so a
/// push to CmuxNextAccounts (a row, a header, a string, the palette) gets a before and after without the app.
@MainActor
public struct AccountsUiScene {
    public init() {}

    /// Opens the scene's window and returns what the caller keeps alive for the shot.
    public static func show() -> [AnyObject] {
        let services = MockAccountsServices()
        let model = AccountsModel(services: services)
        let root = AccountsSectionView(model: model, palette: .app)
            .padding(20)
            .frame(width: 560)
        let host = NSHostingView(rootView: root)
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: NSSize(width: 560, height: max(size.height, 480))),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Accounts"
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        return [services, model, window]
    }
}
#endif
