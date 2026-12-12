public import CmuxNextActions
public import CmuxNextApps

/// Toggle Custom Sidebar (`sidebar.custom.toggle`, Lawrence 2026-11-09: "make it easier to toggle the
/// custom sidebar"). One press shows or hides the user's custom sidebar, the `local/customize` app,
/// from the palette (checked while shown), its shortcut, the sidebar's Options menu (Show or Hide
/// Custom Sidebar) and `cmux sidebar toggle-custom`. It flips the app's hidden flag, the one
/// Hide App writes and the supervisor keeps across relaunches, so the section, the row decorations
/// and the hover card go and come back together. With no installed app it does nothing: it never
/// creates a sidebar, so a stray press cannot put sample content in the person's sidebar. The menus
/// leave the row out and a run is refused.
@MainActor
public struct CustomSidebarToggle {
    /// The action.
    public static let id: ActionID = "sidebar.custom.toggle"
    /// The user's customization app.
    static let appID = "local/customize"

    private let apps: @MainActor () -> AppsClient?

    /// - Parameter apps: The app supervisor's client; nil makes a press do nothing.
    public init(apps: @escaping @MainActor () -> AppsClient?) {
        self.apps = apps
    }

    /// Binds the action, its menu titles and its palette check.
    public func bind(into registry: ActionRegistry) {
        let apps = apps
        let state = { @MainActor in CustomSidebarState(record: apps()?.app(Self.appID)) }
        let unavailable = { @MainActor () -> String? in
            guard let client = apps() else { return nil }
            return client.unavailableReason?.text ?? (state() == .missing ? CustomSidebarStrings.none : nil)
        }
        registry.bindEffect(Self.id, unavailable: unavailable) { invocation in
            guard let client = apps() else { return .done }
            guard let change = state().toggleChange else { return .refused(CustomSidebarStrings.none) }
            let origin = AppOrigin(rawValue: invocation.origin.rawValue) ?? .script
            // The client shows the change at once (a pending intent) and drops it if the supervisor refuses.
            return .applied(result: {
                do throws(AppsClientError) {
                    try await client.set(Self.appID, change, origin: origin)
                    return .success([:])
                } catch {
                    return .failure(ActionWorkFailure(error.description))
                }
            })
        }
        ActionTargetVisibility.hideFromMenus(Self.id, in: registry) { state() == .missing }
        ActionTargetTitles.set(Self.id, in: registry) { _ in
            switch state() {
            case .shown: CustomSidebarStrings.hide
            case .hidden: CustomSidebarStrings.show
            case .missing: nil
            }
        }
        ActionTargetTitles.setPaletteState(Self.id, in: registry) { state() == .shown }
    }
}
