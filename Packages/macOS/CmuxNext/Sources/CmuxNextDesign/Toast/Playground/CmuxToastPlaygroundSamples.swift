/// The Toast Playground's samples: one toast of every kind the app shows. English developer text, as every
/// Debug Settings sample is.
struct CmuxToastPlaygroundSamples {
    /// A hint, a notice with Don't Show Again, an Undo, a Details, an error and a prompt with two actions.
    static let kinds: [CmuxToast] = [
        CmuxToast(id: "playground.hint", message: "Option or Shift + drag selects text"),
        CmuxToast(id: "playground.notice", message: "Copied the link to “Release notes”", detail: "https://cmux.com/changelog", tone: .success),
        CmuxToast(id: "playground.undo", message: "Closed “zsh”", action: .undo()),
        CmuxToast(id: "playground.details", message: "Couldn’t save “notes.md”: the disk is full",
                  detail: "fs.no_space: write(2) returned ENOSPC", action: .details("Details"), tone: .warning),
        CmuxToast(id: "playground.error", message: "No room for another split", tone: .error),
        CmuxToast(id: "playground.prompt", message: "A server update is ready", detail: "cmux-tui 0.214 restarts your sessions in place",
                  action: CmuxToast.Action(title: "Restart"), secondaryAction: CmuxToast.Action(title: "Later"),
                  duration: CmuxToast.untilClosed),
    ]

    /// A person's own sidebar move the reducer refused (`nesting`), three ways (Leo, 2026-11-14, on the generic
    /// "The sidebar did not make this move.": "what am i seeing here"). The app ships the first: the reason alone,
    /// in the reducer's words (`sidebar_change_failure`); the row springing back already shows the move did not happen.
    static let sidebarRefusals: [CmuxToast] = [
        CmuxToast(id: "playground.sidebarRefusal.reason", message: "A group can’t go inside itself or nest more than 16 deep."),
        CmuxToast(id: "playground.sidebarRefusal.verb", message: "Can’t move “Work”: a group can’t go inside itself or nest more than 16 deep."),
        CmuxToast(id: "playground.sidebarRefusal.detail", message: "“Work” went back",
                  detail: "A group can’t go inside itself or nest more than 16 deep.", tone: .warning),
    ]

    /// What every light and dark sheet shows, in order: every kind, then the sidebar refusal's three copies
    /// (#43233). The sheets and their test read this one list.
    /// Screenshot only (CMUX-1240, never landed): the memory pressure toast as MemoryPressureToast builds it.
    static let memoryPressure: [CmuxToast] = [
        CmuxToast(id: "playground.memoryPressure.critical",
                  message: "cmux uses 1.1 GB. Programs running in cmux use 2.4 GB: perl (1.5 GB) in api-server and python3 (802 MB) in ios-app.",
                  detail: "macOS counts the programs you run in cmux terminals and agents as cmux. Stop asks them to quit, as Activity Monitor\u{2019}s Quit does.",
                  action: CmuxToast.Action(title: "Stop perl"), secondaryAction: CmuxToast.Action(title: "Show"),
                  duration: CmuxToast.untilClosed, tone: .error),
        CmuxToast(id: "playground.memoryPressure.warning",
                  message: "cmux uses 1.1 GB. Programs running in cmux use 51 GB: rustc \u{00D7}4 (48 GB) in acpmux, node \u{00D7}12 (2.1 GB) in web and tsgolint (900 MB) in web.",
                  detail: "macOS counts the programs you run in cmux terminals and agents as cmux. Stop asks them to quit, as Activity Monitor\u{2019}s Quit does.",
                  action: CmuxToast.Action(title: "Stop rustc \u{00D7}4"), secondaryAction: CmuxToast.Action(title: "Show"),
                  duration: CmuxToast.untilClosed, tone: .warning),
    ]

    static let sheet: [CmuxToast] = memoryPressure

    /// What Fire it shows, as real toasts in the window: a hint, an Undo and a prompt (the stack's three).
    static let fired: [CmuxToast] = [kinds[0], kinds[2], kinds[5]]
}
