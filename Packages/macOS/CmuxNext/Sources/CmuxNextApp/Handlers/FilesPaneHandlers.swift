import CmuxNextActions

/// Files pane actions (u2360): `files.open` and Open Files as Pane open a Files tab on the focused pane's folder, on its machine.
/// A run's `path` is on this Mac, or on the machine of the pane it names. A user run selects the tab, automation keeps the focus.
enum FilesPaneHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        services.pages.register(services.viewers.filesPanes)
        registry.bind("files.open", run: { invocation in
            try services.viewers.filesPanes.open(from: services.windows.active?.focusedPane, focus: invocation.allowsViewChange)
        })
        registry.bind("palette.openFilesPane", run: { invocation in
            guard let pane = context.openAsPaneSource(invocation) else { return }
            try services.viewers.filesPanes.open(from: pane, path: invocation["path"]?.stringValue, pathIsThisMacs: !context.namesPane(invocation), focus: invocation.allowsViewChange)
        })
    }
}
