#if DEBUG
public import AppKit

/// DEBUG ONLY: the UI shell's Accounts scene (Prototypes/UiLayerHost `cmux-ui-accounts --shoot DIR --scene
/// accounts-section`, goal auto-ui-preview-under-60s). Builds ``AccountsModel`` over ``MockAccountsServices``
/// (signed in to cmux, a team, Codex and Claude signed in, Gemini expired, Ollama local) and opens the window;
/// `UiAccountsHostMain` supplies the SwiftUI hosting view for ``AccountsSectionView`` so `CmuxNextAccounts` adds
/// no new SwiftUI-importing file (`scripts/cmux-next/check-no-swiftui.py`).
@MainActor
public struct AccountsUiScene {
    public init() {}

    /// Opens the scene's window hosting the view returned by `makeView` and returns what the caller keeps alive for the shot.
    public static func show(hosting makeView: @MainActor (AccountsModel) -> NSView) -> [AnyObject] {
        let services = MockAccountsServices()
        let model = AccountsModel(services: services)
        let host = makeView(model)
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
