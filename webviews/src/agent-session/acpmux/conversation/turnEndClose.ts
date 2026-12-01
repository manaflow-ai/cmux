// A turn's "Worked for" closes when the turn ends (Lucas, 2026-11-11: "the Worked for should ALWAYS
// collapse when the turn has ended"): on the shown chat's step from working to idle, the pane takes its
// last turn's keys out of the open folds and forgets the lines the reader opened in it (App.tsx).
//
// The pane noticed that step with React state it set while rendering, on every change of the chat's
// running state: React drew the pane again at once, so each turn's start and its end drew it twice
// (test/agent-pane-tool-tick-pane-renders.test.ts, Leo, 2026-11-04: "Interaction cost stays constant").
// The watch below is read during render instead, like the composer's Stop presence (turnPresence.ts):
// a turn's start and end are one pane render each. `see` gives the same answer for the same inputs, so a
// render React runs again agrees with the first.
import type { AcpmuxRow } from "../../../chat/transcript/model";
import { lastTurnWorkedKeys } from "./turnEndHold";

/// The turn the shown chat last saw end: its chat, its keys (its prompt's and each steer's, the last
/// naming the turn), the rows it ended with.
export type ClosedTurn = { session?: string; keys: readonly string[]; rows: readonly AcpmuxRow[] };

export class TurnEndWatch {
  private session: string | undefined;
  private working = false;
  private closedLast: ClosedTurn | undefined;
  private foldsClosedFor: ClosedTurn | undefined;

  /// The last turn seen to end, the shown chat's running state as this render reads it: the same object
  /// until another turn ends, so the pane closes each one once (a layout effect on it).
  see(session: string | undefined, working: boolean, rows: readonly AcpmuxRow[]): ClosedTurn | undefined {
    if (session !== this.session || working !== this.working) {
      const ended = session === this.session && this.working && !working;
      this.session = session;
      this.working = working;
      const keys = ended ? lastTurnWorkedKeys(rows) : [];
      if (keys.length) this.closedLast = { session, keys, rows };
    }
    return this.closedLast;
  }

  /// The open folds without `closed`'s keys, once per turn and only when one of them is open: the
  /// pane sets them in the render that saw the turn end, so the frame draws the turn closed (a render
  /// again only then). Undefined when there is nothing to close.
  foldsWithout(closed: ClosedTurn | undefined, folds: ReadonlySet<string>): Set<string> | undefined {
    if (!closed || closed === this.foldsClosedFor) return undefined;
    this.foldsClosedFor = closed;
    if (!closed.keys.some((key) => folds.has(key))) return undefined;
    const next = new Set(folds);
    for (const key of closed.keys) next.delete(key);
    return next;
  }
}
