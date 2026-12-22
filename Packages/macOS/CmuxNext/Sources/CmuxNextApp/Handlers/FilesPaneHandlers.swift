import CmuxNextActions

/// Files actions (u2360): `files.open` opens a new Files tab on the home folder;
/// a user run selects it, automation opens it without moving focus. Open Files as
/// Pane opens a new Files page in a right-side split on the focused folder, or the
/// CLI's `--pane` or `--path`.
enum FilesPaneHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        services.pages.register(services.viewers.filesPanes)
        registry.bind("files.open", run: { invocation in
            try services.viewers.filesPanes.open(focus: invocation.allowsViewChange)
        })
        registry.bind("palette.openFilesPane", run: { invocation in
            guard let folder = context.openAsPaneFolder(invocation) else { return }
            try services.viewers.filesPanes.openInSplit(folder: folder, focus: invocation.allowsViewChange)
        })
    }
}
