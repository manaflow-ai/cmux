import type { AcpmuxSnapshot } from "./model";

/// One chat keeps one view for its whole life (Leo, 2026-12-08: "are there other casees where it'd
/// reload the chat? we basically never want that"; "i also want my composer/the pane to not reload
/// when im picking between things").
///
/// A chat on screen can move to another acpmux session without the person leaving it: a harness or
/// account pick in an empty chat starts the new agent's session and shows it in place
/// (harnessSwitch.ts), and a send after a pick of another harness's model forks the conversation into
/// a new session in the same pane (`chat.switchModel`). React keyed on the session id then threw the
/// composer's parts, the transcript's minimap, the header and the tray away twice per pick (old id,
/// none while the start ran, new id). The pane keys its views on the chat instead: the first session
/// of the line of sessions the pane moved through without the person opening another chat. A new
/// session id flows in as data under that key.
///
/// The roots are kept per pane (one HarnessSwitch per pane) and grow by one entry per switch.
export class ChatLineage {
  private readonly roots = new Map<string, string>();
  private version = 0;

  /// `next` continues the chat `from` showed in this pane. Undefined on either side links nothing.
  link(from: string | undefined, next: string | undefined): boolean {
    if (!from || !next || from === next) return false;
    const root = this.of(from)!;
    // Back to a session this chat already ran (an empty chat the switch left, reused): it is the
    // root or already under it.
    if (root === next || this.roots.get(next) === root) return false;
    this.roots.set(next, root);
    // A session that was itself a root (a chat the pane showed before) now reads as this chat.
    for (const [session, owner] of this.roots) if (owner === next) this.roots.set(session, root);
    this.version += 1;
    return true;
  }

  /// The chat `sessionId` belongs to in this pane: its line's first session, else itself.
  of(sessionId: string | undefined): string | undefined {
    if (!sessionId) return undefined;
    return this.roots.get(sessionId) ?? sessionId;
  }

  /// Changes each time a link lands, so a memo over `of` reads again.
  get revision(): number {
    return this.version;
  }
}

/// The pane is continuing a chat while its switch is drawn, or while a new session id for that chat
/// is on screen. A lineage key without a session is the stale empty-page snapshot during a New Tab
/// mount, so it must not suppress the New Tab page.
export function continuesChat(snapshot: Pick<AcpmuxSnapshot, "chatKey" | "sessionId" | "switching">): boolean {
  return (
    snapshot.chatKey !== undefined &&
    (snapshot.switching !== undefined || (snapshot.sessionId !== undefined && snapshot.chatKey !== snapshot.sessionId))
  );
}

/// The key a pane's chat views take (`AcpmuxSnapshot.chatKey`): the chat of the session on screen,
/// or, while a switch the pane shows is starting its session (no session on screen yet), the chat
/// the switch began from. Undefined with neither: no chat (a New Tab before any start).
export function chatKeyFor(
  lineage: Pick<ChatLineage, "of">,
  sessionId: string | undefined,
  intent: { shown: boolean; from?: string; sessionId?: string } | undefined,
): string | undefined {
  if (intent?.shown && intent.from && (!sessionId || sessionId === intent.sessionId)) return lineage.of(intent.from);
  return lineage.of(sessionId);
}
