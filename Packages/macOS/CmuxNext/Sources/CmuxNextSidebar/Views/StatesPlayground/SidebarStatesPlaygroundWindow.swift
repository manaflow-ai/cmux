public import AppKit
public import CmuxNextDesign

/// The Sidebar States Playground's window (`debug.sidebarStatesPlayground`, Debug menu > Sidebar States Playground,
/// DEV and NIGHTLY; Lawrence msg 19746). ``show(themes:)`` opens ``SidebarLivePlaygroundView`` in its own window,
/// or raises it when open. The App's action holds one; the window lives as long as it does.
@MainActor public final class SidebarStatesPlaygroundWindow {
    private var window: NSWindow?
    private var matrixWindow: NSWindow?
    private let design: DesignSettings
    private let sections: @MainActor () -> [SidebarStatesPlaygroundSection]

    /// Creates the window's owner; nothing draws until ``show(themes:)``.
    /// - Parameters:
    ///   - design: The settings the real sidebar views read (`DesignSettings.shared`: the row tokens read it). The
    ///     playground restores density and text-size edits when the window closes.
    ///   - sections: Sections other packages draw below the sidebar's own sheets (the App's Home filter), read when the
    ///     window opens; none by default.
    public init(design: DesignSettings, sections: @escaping @MainActor () -> [SidebarStatesPlaygroundSection] = { [] }) {
        self.design = design
        self.sections = sections
    }

    /// Opens the playground window, or brings the open one to the front.
    /// - Parameter themes: The light and dark sheets' themes.
    public func show(themes: SidebarStatesPlaygroundThemes) {
        let live = window ?? SidebarLivePlaygroundView.makeWindow(design: design, themes: themes) { [weak self] in self?.showMatrix(themes: themes) }
        self.window = live
        (live.contentView as? SidebarLivePlaygroundView)?.syncControls()
        live.makeKeyAndOrderFront(nil)
    }

    private func showMatrix(themes: SidebarStatesPlaygroundThemes) {
        let matrix = matrixWindow ?? SidebarStatesPlaygroundView.makeWindow(
            renderer: SidebarStatesPlaygroundRenderer(design: design, themes: themes),
            sections: [BusyUnreadPlaygroundSection().section(), GroupBackgroundPlaygroundSection().section(),
                       WorkspaceColorPlaygroundSection().section()] + sections())
        matrix.title = "\(Strings.statesPlaygroundTitle) · Matrix"
        self.matrixWindow = matrix
        matrix.makeKeyAndOrderFront(nil)
    }
}
