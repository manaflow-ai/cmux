// Fork on a chat its own machine forks (messageMenu.ts `forksOnMachine`): a Cloud or SSH chat, whose
// page talks to the app's wire rather than an acpmux, so the pane's own `acp.session.fork` is not
// there (cmux#66587).

export type ForkOnMachineDeps = {
  /// That machine forks the chat through the turn `boundary` ends, or as it is now (`live`), and
  /// tags the fork the chat's side chat (direct.ts `sideChatOnMachine`).
  fork: (boundary: number | "live") => Promise<{ sessionId: string } | undefined>;
  /// The app opens the fork beside the chat (`chat.sideChat`), as New side chat and `/fork` do.
  open: (sessionId: string) => Promise<unknown>;
  /// A fork the app could not open is taken back, never left as a chat nobody sees.
  takeBack: (sessionId: string) => void;
  /// The fork made nothing or was refused: the pane says it could not fork.
  failed: () => void;
};

/// Fork from here, the chat menu's Fork and Fork Conversation on such a chat: answers the fork's id
/// once it is open beside the chat, or undefined when none opened (the Fork button then shows its
/// failed state, as for a refused local fork). It always opens beside the chat, as `/fork` does: the
/// machine's fork is that chat's side chat, so a picked placement (a window, a tab) is not offered.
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
    try {
      await deps.open(forked.sessionId);
    } catch {
      deps.takeBack(forked.sessionId);
      deps.failed();
      return undefined;
    }
    return forked.sessionId;
  } catch {
    deps.failed();
    return undefined;
  }
}
