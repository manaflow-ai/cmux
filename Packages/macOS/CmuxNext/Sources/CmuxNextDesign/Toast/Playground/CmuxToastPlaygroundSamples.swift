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

    /// The prompts a pane draws in place on the shared toast (``CmuxToastSlot``): a remote desktop's high latency
    /// and a page that stopped answering (Lawrence, 2026-12-03: "we need to reuse code for all the
    /// toasts/confirmation prompt type things").
    static let inPlacePrompts: [CmuxToast] = [
        CmuxToast(id: "playground.remoteLatency", message: "View only: high latency",
                  detail: "240 ms, relay. Control turns off above 150 ms.", action: CmuxToast.Action(title: "Control Anyway"),
                  duration: CmuxToast.untilClosed, tone: .warning),
        CmuxToast(id: "playground.pageUnresponsive", message: "Page unresponsive",
                  detail: "You can wait for it to respond or exit the page.", action: CmuxToast.Action(title: "Wait"),
                  secondaryAction: CmuxToast.Action(title: "Exit page"), duration: CmuxToast.untilClosed, tone: .warning),
    ]

    /// One kind asked about twice (Lawrence, 2026-12-04, two resume toasts piled over a terminal): before, a
    /// toast each; now one question for both (``AgentResumeOffers`` groups the offers that arrive while one shows).
    static let grouped: [CmuxToast] = [
        CmuxToast(id: "playground.resume.opencode", message: "Turn on resume for OpenCode?", action: CmuxToast.Action(title: "Turn On"),
                  secondaryAction: CmuxToast.Action(title: "Never for OpenCode"), duration: CmuxToast.untilClosed),
        CmuxToast(id: "playground.resume.pi", message: "Turn on resume for Pi?", action: CmuxToast.Action(title: "Turn On"),
                  secondaryAction: CmuxToast.Action(title: "Never for Pi"), duration: CmuxToast.untilClosed),
        CmuxToast(id: "playground.resume.grouped", message: "Turn on resume for OpenCode and Pi?", action: CmuxToast.Action(title: "Turn On"),
                  secondaryAction: CmuxToast.Action(title: "Never for OpenCode and Pi"), duration: CmuxToast.untilClosed),
    ]

    /// What every light and dark sheet shows, in order: every kind, the in-place prompts, one kind asked twice
    /// then grouped, then the sidebar refusal's three copies (#43233). The sheets and their test read this one list.
    static let sheet: [CmuxToast] = kinds + inPlacePrompts + grouped + sidebarRefusals

    /// What Fire it shows, as real toasts in the window: a hint, an Undo and a prompt (the stack's three).
    static let fired: [CmuxToast] = [kinds[0], kinds[2], kinds[5]]
}
