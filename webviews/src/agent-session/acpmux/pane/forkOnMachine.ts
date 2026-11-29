// Fork on a chat its own machine forks (messageMenu.ts `forksOnMachine`): a Cloud or SSH chat, whose
// page talks to the app's wire rather than an acpmux, so the pane's own `acp.session.fork` is not
// there (cmux#66587).

export type ForkOnMachineDeps = {
  /// That machine forks the chat through the turn `boundary` ends, or as it is now (`live`), and
  /// tags the fork the chat's side chat (direct.ts `sideChatOnMachine`).
  fork: (boundary: number | "live") => Promise<{ sessionId: string } | undefined>;
  /// The app opens the fork beside the chat (`chat.sideChat`), as New side chat and `/fork` do.
  open: (sessionId: string) => Promise<unknown>;
  /// The fork made nothing or was refused: the pane says it could not fork.
  failed: () => void;
};

/// Fork from here, the chat menu's Fork and Fork Conversation on such a chat: answers the fork's id
/// once it is open beside the chat, or undefined when none opened (the Fork button then shows its
/// failed state, as for a refused local fork).
export async function forkOnMachine(boundary: number | "live", deps: ForkOnMachineDeps): Promise<string | undefined> {
  if (boundary !== "live" && !(Number.isInteger(boundary) && boundary > 0)) {
    deps.failed();
    return undefined;
  }
  try {
    const forked = await deps.fork(boundary);
    if (!forked?.sessionId) {
      deps.failed();
      return undefined;
    }
    await deps.open(forked.sessionId);
    return forked.sessionId;
  } catch {
    deps.failed();
    return undefined;
  }
}
