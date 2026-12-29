// A subagent's own records, read on their own when the chat's loaded page no longer holds that
// subagent (acpmux `_acpmux/events {subagent}`, hub/paging.rs `EventFilter::of_subagent`). A pane
// opened on an old, finished subagent draws that subagent's rows and state, never the chat it
// belongs to. Leo, 2026-11-07, on a subagent tab that drew its parent's transcript: "is this your
// sub-agent, or is this literally just a duplicate of you?"
import { ownLogRetryDelay } from "./subagentPaneKeep";
import { useEffect, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import type { AcpmuxRow } from "../model";
import { SubagentFold, type Event, type Subagent, SUBAGENTS } from "./subagentFold";
import type { Folds } from "../conversation/viewFolds";
import { SUBAGENT_EMPTY, childView, subagentsIn } from "./subagentRows";

/// One record of the log, as `_acpmux/events` sends it.
export type OwnLogRecord = { seq: number; at: number; dir: string; kind: string; msg?: any };
/// What the fold needs of the chat to attribute the records as the chat's own fold does
/// (direct.ts `reduceEvent`): its acpmux session, its harness and its agent's own thread.
export type OwnLogChat = { session?: string; harness?: string; thread?: string };
/// Reads subagent `id`'s records of the chat the pane shows, oldest first. A long log hands its
/// newest page to `onNewest` first, for the pane to draw while the rest is read.
export type ReadOwnLog = (id: string, onNewest?: (records: OwnLogRecord[]) => void) => Promise<OwnLogRecord[]>;

/// The rows and views a fold of only subagent `id`'s records draws, in the shape `childView` reads
/// from the chat's snapshot (its groups, and each subagent's own view).
export type OwnLog = { rows: AcpmuxRow[]; views: Record<string, AcpmuxRow[]>; agent?: Subagent };

/// Folds subagent `id`'s records alone, as the chat's fold would have folded them.
export function foldOwnLog(id: string, records: readonly OwnLogRecord[], chat: OwnLogChat): OwnLog {
  const fold = new SubagentFold();
  fold.session = chat.session;
  fold.harness = chat.harness;
  fold.chat = chat.thread;
  for (let i = 0; i < records.length; i += 1) {
    const record = records[i]!;
    const update =
      record.dir === "in" && record.msg?.method === "session/update" ? record.msg.params?.update : undefined;
    if (update) fold.reduce(record as Event, update);
  }
  const rows = fold.takeRows();
  const all = fold.all();
  let found: Subagent | undefined;
  for (let i = 0; i < all.length; i += 1) {
    if (all[i]!.id === id) {
      found = all[i];
      break;
    }
  }
  return { rows, views: fold.views(), agent: found };
}

/// The view of a subagent the pane has no rows for once its own records came back with none: the
/// empty row. Never the chat's rows (Leo's ask above).
export function missingSubagentView(id: string): AcpmuxRow[] {
  return [{ id: `${id}:empty`, version: 2, at: 0, kind: SUBAGENT_EMPTY }];
}

/// Whether `view` (a `childView`) draws none of the subagent's own rows: only the empty row.
function drawsNothing(view: readonly AcpmuxRow[]): boolean {
  for (let i = 0; i < view.length; i += 1) {
    if (view[i]!.kind === SUBAGENT_EMPTY) return true;
  }
  return false;
}

/// Whether a pane on subagent `id` reads its own records (`useOwnLog`), given the chat's loaded
/// rows: when they do not hold it, when they hold it but none of its own rows (a chat whose loaded
/// page kept its stop and lost its work: the "Subagent stopped" line opened "No messages yet",
/// Leo, 2026-11-12: "NO MESSAGES DISPLAYED?"), and when it is no longer running, whose page may
/// hold only its last rows, unless the page holds its whole run (``holdsWholeRun``). A running
/// subagent the page holds draws live from the chat, and so does a finished one it holds whole:
/// its pane draws its rows in its first frame and never swaps to a fuller read (Leo, 2026-11-22:
/// "they need to be able to load faster and without layout shifts").
export function needsOwnLog(
  id: string,
  chat: { rows: readonly AcpmuxRow[]; views?: Record<string, AcpmuxRow[]>; wholeHistory?: boolean },
): boolean {
  const agent = subagentsIn(chat.rows, chat.views).get(id);
  if (!agent) return true;
  if (!chat.views?.[id]?.length) return true;
  return agent.state !== "running" && !holdsWholeRun(id, chat);
}

/// Whether the chat's loaded rows hold every record of top-level subagent `id`: the chat holds its
/// whole history (`wholeHistory`, no older page left), or a row older than the subagent's first
/// record (its group's `seq`). The loaded page runs without a hole from its first record to the newest,
/// so every later record of the subagent is in it too. A nested subagent (no group row of its own in
/// the chat's rows) is never proven whole here.
export function holdsWholeRun(id: string, chat: { rows: readonly AcpmuxRow[]; wholeHistory?: boolean }): boolean {
  if (chat.wholeHistory) return true;
  let start: number | undefined;
  let earliest = Number.POSITIVE_INFINITY;
  for (let i = 0; i < chat.rows.length; i += 1) {
    const row = chat.rows[i]!;
    if (row.seq === undefined) continue;
    if (row.seq < earliest) earliest = row.seq;
    if (row.kind === SUBAGENTS && row.subagents) {
      for (let j = 0; j < row.subagents.length; j += 1) {
        const agent = row.subagents[j]!;
        if (agent.id === id && agent.parent === null) {
          start = row.seq;
          break;
        }
      }
    }
  }
  return start !== undefined && earliest < start;
}

/// What a pane showing subagent `id` draws: its view from the chat's rows when they hold its own
/// rows, else from its own records (`own.log`), else no row while those are read and empty after.
/// A finished subagent draws the fuller of the two (its own records hold its whole run; the
/// chat's page may hold only its end). Never undefined, which would draw the chat's own rows in
/// the subagent's place.
export function subagentPaneView(
  id: string,
  chat: { rows: readonly AcpmuxRow[]; views?: Record<string, AcpmuxRow[]> },
  own: { log?: OwnLog; loading: boolean },
  expanded: Folds,
): AcpmuxRow[] {
  const fromChat = childView(id, chat.rows, chat.views, expanded);
  const fromOwn = own.log && childView(id, own.log.rows, own.log.views, expanded);
  const chatDraws = fromChat !== undefined && !drawsNothing(fromChat);
  const ownDraws = fromOwn !== undefined && !drawsNothing(fromOwn);
  if (chatDraws && ownDraws) {
    const running = subagentsIn(chat.rows, chat.views).get(id)?.state === "running";
    const longer = (own.log?.views[id]?.length ?? 0) > (chat.views?.[id]?.length ?? 0);
    return !running && longer ? fromOwn! : fromChat!;
  }
  if (chatDraws) return fromChat!;
  if (ownDraws) return fromOwn!;
  // Nothing of its own to draw yet: no row while its records are read, so the transcript shows its
  // loading mark in the view's middle (transcriptLoading.ts); the empty row the chat or its records
  // give it after.
  if (own.loading) return [];
  return fromChat ?? fromOwn ?? missingSubagentView(id);
}

type OwnLogState = { key: string; log?: OwnLog; done: boolean; failed?: boolean; failures?: number };

/// Subagent `id`'s own log while the pane needs it (`id` set: a subagent the chat's rows do not
/// hold), read once per chat and subagent while `connected`. `loading` until a read succeeds or
/// comes back empty. A failed read (no link yet, a dropped one, a daemon too loaded to answer) stays
/// loading and reads again: when the link is up again, and after a growing wait while it stays up
/// (subagentPaneKeep.ts `ownLogRetryDelay`). It never settles as empty or as the chat.
export function useOwnLog(
  id: string | undefined,
  chat: OwnLogChat,
  read: ReadOwnLog,
  connected = true,
): { log?: OwnLog; loading: boolean } {
  const key = id && chat.session ? `${chat.session}\u001f${id}` : undefined;
  const [state, setState] = useState<OwnLogState>();
  const [retry, setRetry] = useState(0);
  const settled = state?.key === key && state?.done === true;
  useEffect(() => {
    if (!key || !id || !connected || settled) return;
    let live = true;
    setState((now) => (now?.key === key ? now : { key, done: false }));
    // Its newest page draws while the older ones are read; still loading until the whole read ends.
    const onNewest = (records: OwnLogRecord[]) =>
      live && setState({ key, done: false, log: foldOwnLog(id, records, chat) });
    read(id, onNewest).then(
      (records) => live && setState({ key, done: true, log: foldOwnLog(id, records, chat) }),
      () =>
        live &&
        setState((now) => ({
          key,
          done: false,
          failed: true,
          failures: (now?.key === key ? (now.failures ?? 0) : 0) + 1,
          log: now?.key === key ? now.log : undefined,
        })),
    );
    return () => {
      live = false;
    };
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- one read per chat, subagent and link; `chat` and `read` are read then
  }, [key, connected, settled, retry]);
  const failures = state?.key === key && state?.failed ? (state.failures ?? 1) : 0;
  useEffect(() => {
    if (!failures || !connected) return;
    const start = Date.now();
    const dueAt = start + ownLogRetryDelay(failures);
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe: (() => void) | undefined;
    let active = true;
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const stop = () => {
      active = false;
      clear();
      unsubscribe?.();
      unsubscribe = undefined;
    };
    const trigger = () => {
      timer = undefined;
      if (!active) return;
      stop();
      setRetry((n) => n + 1);
    };
    const arm = (at: number) => {
      if (!active || timer !== undefined) return;
      const left = dueAt - at;
      if (left <= 0) {
        trigger();
        return;
      }
      // timeout: subagent own-log retry backoff; hibernates while hidden.
      timer = setTimeout(trigger, left);
    };
    if (!isPageHidden()) arm(start);
    if (active) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (!active) return;
        if (hidden) clear();
        else arm(Date.now());
      });
    }
    return stop;
  }, [failures, connected]);
  if (!key) return { loading: false };
  const mine = state?.key === key ? state : undefined;
  return { log: mine?.log, loading: !mine?.done };
}
