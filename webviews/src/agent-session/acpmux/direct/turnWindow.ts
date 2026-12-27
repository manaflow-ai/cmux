// Older history as windows of whole turns: the daemon's `turn-window-v1` read (`_acpmux/events`
// `{turns, cursor}`, hub/turn_window.rs). A window starts at the prompt that opened its oldest turn,
// so a page lands as whole turns and no turn is drawn half until the next page. The person's ask
// (Leo): "size it per the loaded chat, and simply load "enough" and have that sliding window and
// favour recency". On wherever the daemon offers the capability (#71241); an older daemon keeps the
// `beforeSeq` page.

/// The daemon's capability for `_acpmux/events` `{turns, cursor}`.
export const TURN_WINDOW_CAPABILITY = "turn-window-v1";
/// Turns a scrolling older read asks for; the page's byte and record caps still end it first in a
/// chat of long turns (the reply's cursor then points at the page's oldest record).
export const OLDER_WINDOW_TURNS = 24;
/// Turns a resting older read (`loadOlder` `rising` false) asks for, as OLDER_REST_PAGE_BYTES keeps
/// that read small.
export const OLDER_REST_WINDOW_TURNS = 8;

/// The cursors window replies gave, by the seq of the oldest record each page held: the next older
/// read before that seq sends the daemon's own cursor back. A read with no reply behind it (the first
/// older read after the open's page, a trimmed window's new top) names the seq in the daemon's
/// form, `w1.<seq>` ("the turns before seq", server/requests/events.rs `window_cursor`).
export class TurnWindowCursors {
  private readonly bySeq = new Map<string, string>();

  /// Cursor for `sessionId`'s window before `before`.
  before(sessionId: string, before: number): string {
    const key = `${sessionId}\u0000${before}`;
    const hit = this.bySeq.get(key);
    if (hit !== undefined) {
      this.bySeq.delete(key);
      this.bySeq.set(key, hit);
      return hit;
    }
    return `w1.${before}`;
  }

  /// Keeps a reply's cursor against its page's oldest record; a few at most (reads chain down).
  note(sessionId: string, oldest: number | undefined, cursor: unknown): void {
    if (oldest === undefined || typeof cursor !== "string") return;
    const key = `${sessionId}\u0000${oldest}`;
    this.bySeq.delete(key);
    this.bySeq.set(key, cursor);
    while (this.bySeq.size > 8) this.bySeq.delete(this.bySeq.keys().next().value!);
  }
}

/// A window reply as the `beforeSeq` page's shape: a null cursor means the read reached the chat's
/// first record, so no older page remains whatever `hasMore` says.
export function windowReplyAsPage(result: any): any {
  if (!result || typeof result !== "object" || !("cursor" in result)) return result;
  return result.cursor === null ? { ...result, hasMore: false } : result;
}
