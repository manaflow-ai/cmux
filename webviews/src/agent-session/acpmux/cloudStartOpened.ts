import { CLOUD_CHAT_NOT_SHOWN, type CloudStartProgress } from "./cloudStartProgress";
import { translate } from "./i18n";

/// A Cloud start the host opened, until its chat shows (Austin, 2026-11-27: "the initial chat loads and then when we
/// do a “transition” to a cloud chat it likes blinks out and then changes the chat… sometimes there is an error and
/// the chat just goes blank and stuff or loads forever").
///
/// A start in place keeps this page (cmux-cloud-start-core `one_pane`): its socket closes, its reconnect starts the
/// chat on the Cloud machine, and `cloud.startChat` answers ok meanwhile. Clearing the card on that answer drew an
/// empty chat (no session, no rows) until the Cloud chat's first frame came: the blink. A start whose Cloud session
/// then failed left that empty chat for good. The card, with the sent prompt, now stays until the Cloud chat's first
/// page has a row of its own, and a failure on the way turns it into the failed card, prompt kept.

/// What the page shows of its chat now, as far as the hand-off reads it.
export type CloudStartOpenedView = {
  /// The chat the snapshot shows (undefined before the Cloud session's first frame).
  sessionId?: string;
  rows: readonly { kind: string; at: number; text?: unknown; id?: string; continued?: boolean }[];
  /// The host's failure to hand the page acpmux, once the pane shows it (App.tsx `hostErrorShown`).
  hostError?: string;
};

/// The host answered start `key` ok: the card stays, marked opened, until the chat shows (`cloudStartOpenedSettled`).
export function cloudStartOpened(
  current: CloudStartProgress | undefined,
  key: string,
  now: number = Date.now(),
): CloudStartProgress | undefined {
  if (current?.key !== key || current.state !== "starting") return current;
  const { ask: _ask, signingIn: _signingIn, stalled: _stalled, ...rest } = current;
  return { ...rest, opened: true, advancedAt: now };
}

/// Whether the Cloud chat's first page is drawn: its session, with a row that is not only a notice.
export function cloudChatFirstPage(view: CloudStartOpenedView): boolean {
  return Boolean(view.sessionId) && view.rows.some((row) => row.kind !== "notice");
}

/// An opened start as the chat stands now: gone once the Cloud chat's first page is drawn; failed, in the
/// failure's own words, when the pane's line to the host failed or the chat's start said why (a notice row since the
/// open and nothing else); else as it was (its stall bound, `watchCloudStartStall`, still runs).
export function cloudStartOpenedSettled(
  current: CloudStartProgress | undefined,
  view: CloudStartOpenedView,
): CloudStartProgress | undefined {
  if (!current?.opened || current.state !== "starting") return current;
  if (cloudChatFirstPage(view)) return undefined;
  const since = current.advancedAt ?? 0;
  const notice = view.rows.find(
    (row) => row.kind === "notice" && row.at >= since && typeof row.text === "string" && row.text,
  );
  const message = view.hostError || (notice?.text as string | undefined);
  if (!message) return current;
  const { opened: _opened, stalled: _stalled, ...rest } = current;
  return { ...rest, state: "failed", code: "cloud_chat_open_failed", message, retryable: false };
}

/// Whether the card shows for an opened start: until the Cloud chat's first page is drawn.
export function cloudStartWaitsForFirstPage(
  start: CloudStartProgress | undefined,
  view: CloudStartOpenedView,
): boolean {
  return start?.opened === true && !cloudChatFirstPage(view);
}

/// How long an opened start may go without the Cloud chat's first page before the card says so, with a way on. The
/// host answered ok only once the chat opened on its machine, so its first frame is a round trip away; a minute
/// without it is a chat that is not coming by itself ("loads forever"). The 5-minute stall bound
/// (`watchCloudStartStall`) stays as the backstop.
export const CLOUD_CHAT_SHOW_MS = 60_000;

/// The Cloud chat start `key` opened never drew within CLOUD_CHAT_SHOW_MS: failed, named, its prompt kept, with Retry
/// (a tab reload, which attaches the chat again; never a second billed start) and Not now.
export function cloudChatNotShown(
  current: CloudStartProgress | undefined,
  key: string,
): CloudStartProgress | undefined {
  if (!current || current.key !== key || !current.opened || current.state !== "starting") return current;
  // `opened` stays: the failed card shows until a first page draws (cloudStartWaitsForFirstPage), never a blank tab.
  const { stalled: _stalled, ...rest } = current;
  return {
    ...rest,
    state: "failed",
    code: CLOUD_CHAT_NOT_SHOWN,
    message: translate("cloudStart.chatNotShown"),
    retryable: false,
  };
}

/// Arms the show timer for an opened start: `fire(key)` runs CLOUD_CHAT_SHOW_MS after the open (`advancedAt`). Any
/// other start arms nothing. Returns the disarm; the caller re-arms on each new `start`.
export function watchCloudChatShow(
  start: CloudStartProgress | undefined,
  fire: (key: string) => void,
  ms: number = CLOUD_CHAT_SHOW_MS,
  schedule: (run: () => void, ms: number) => () => void = (run, after) => {
    const timer = setTimeout(run, after);
    return () => clearTimeout(timer);
  },
  now: number = Date.now(),
): () => void {
  if (!start?.opened || start.state !== "starting") return () => undefined;
  const key = start.key;
  const left = start.advancedAt === undefined ? ms : Math.max(0, start.advancedAt + ms - now);
  return schedule(() => fire(key), left);
}

/// The start's clock, carried into the Cloud chat it opened. The card counts from Send across its stages ("Starting
/// Cloud machine", then "Starting Claude"), but the chat's "Working for" counted from the pending prompt's send or
/// the agent's own `turn_started` on the machine, so the line went back to 0s at the hand-off. The chat's first turn
/// now counts from Send too, and so does its finished "Worked for": the turn's summary counted from the prompt's
/// record on the machine, which left out the machine start, the agent start and the model route (Austin,
/// 2026-12-01: "the worked for 0s is misleading because it omits the time spent to start the machine and start
/// claude and stuff and then get the token... it should not just go back to 0 for no reason"). `startedAt` is this
/// computer's clock (Date.now at Send). `ended`: the first turn is over, so the live line is no longer this clock's.
/// `summaryId`: that turn's summary row, the one row whose time counts from Send from then on, and `durationMs`
/// that time, fixed when the turn ended (the clocks' offset is only known while the chat is connected).
export type CloudStartClock = {
  sessionId: string;
  startedAt: number;
  worked?: boolean;
  ended?: boolean;
  summaryId?: string;
  durationMs?: number;
};

type SummaryRow = { kind: string; at: number; id?: string; continued?: boolean };

/// The newest summary that ends a turn (diff.ts `endsTurn`), walking back from the tail: O(the last turn).
function lastEndedSummary<R extends SummaryRow>(rows: readonly R[] | undefined): R | undefined {
  if (!rows) return undefined;
  for (let at = rows.length - 1; at >= 0; at -= 1) {
    const row = rows[at]!;
    if (row.kind === "turnSummary" && !row.continued) return row.id ? row : undefined;
  }
  return undefined;
}

/// `clock` with its first turn's summary named and timed from Send on the session's clock (`offsetMs` is this
/// computer's clock minus the session's).
function clockEndedAt(clock: CloudStartClock, summary: SummaryRow, offsetMs: number | undefined): CloudStartClock {
  const durationMs = Math.max(0, summary.at - (clock.startedAt - (offsetMs ?? 0)));
  return { ...clock, worked: true, ended: true, summaryId: summary.id, durationMs };
}

/// The clock to carry from start `start` as its card goes for the chat's first page (`cloudChatFirstPage`), if any.
export function cloudStartClockFor(
  start: CloudStartProgress | undefined,
  view: CloudStartOpenedView & { isWorking?: boolean; clockOffsetMs?: number },
): CloudStartClock | undefined {
  if (!start?.opened || start.state !== "starting" || start.startedAt === undefined) return undefined;
  if (!view.sessionId || !cloudChatFirstPage(view)) return undefined;
  const clock = { sessionId: view.sessionId, startedAt: start.startedAt };
  if (view.isWorking) return { ...clock, worked: true };
  const summaries = view.rows.filter((row) => row.kind === "turnSummary" && !row.continued);
  if (summaries.length === 0) return clock;
  // A quick first turn ended before the page drew: only its summary takes the clock, never the next turn's line.
  // More than one ended turn is not a fresh start's first page: no clock.
  const summary = summaries[0]!;
  return summaries.length === 1 && summary.id ? clockEndedAt(clock, summary, view.clockOffsetMs) : undefined;
}

type ClockedRow = {
  kind: string;
  at: number;
  id?: string;
  pending?: boolean;
  failed?: boolean;
  continued?: boolean;
  durationMs?: number;
};
export type ClockedSnapshot<R extends ClockedRow = ClockedRow> = {
  sessionId?: string;
  isWorking: boolean;
  turnStartedAtMs?: number;
  clockOffsetMs?: number;
  rows?: readonly R[];
};

/// The carried clock as the chat stands now: dropped when the pane shows another chat; marked `worked` once its
/// first turn runs, `ended` once that turn is over, and given that turn's summary (`summaryId`) when it is drawn. A
/// turn that ended with no summary before the next one ran has nothing to time: dropped. Returns `clock` itself
/// when nothing changed.
export function cloudStartClockKept(
  clock: CloudStartClock | undefined,
  view: Pick<ClockedSnapshot, "sessionId" | "isWorking" | "rows" | "clockOffsetMs">,
): CloudStartClock | undefined {
  if (!clock) return clock;
  if (view.sessionId !== clock.sessionId) return undefined;
  if (clock.summaryId) return clock;
  if (!clock.worked) return view.isWorking ? { ...clock, worked: true } : clock;
  if (view.isWorking) return clock.ended ? undefined : clock;
  const summary = lastEndedSummary(view.rows);
  if (summary) return clockEndedAt(clock, summary, view.clockOffsetMs);
  return clock.ended ? clock : { ...clock, ended: true };
}

/// One patched summary per recorded row, so a snapshot that changes nothing of it hands back the same object.
const clockedSummaries = new WeakMap<object, { durationMs: number; row: unknown }>();

/// `rows` with the first turn's summary `summaryId` timed `durationMs`, or `rows` itself when the summary is not
/// held or already covers it.
function withSummaryTimed<R extends ClockedRow>(
  rows: readonly R[],
  summaryId: string,
  durationMs: number,
): readonly R[] {
  const at = rows.findIndex((row) => row.id === summaryId);
  const row = at < 0 ? undefined : rows[at];
  if (!row || row.kind !== "turnSummary") return rows;
  if ((row.durationMs ?? 0) >= durationMs) return rows;
  let made = clockedSummaries.get(row);
  if (made?.durationMs !== durationMs) {
    made = { durationMs, row: { ...row, durationMs } };
    clockedSummaries.set(row, made);
  }
  const next = rows.slice();
  next[at] = made.row as R;
  return next;
}

/// The snapshot with its first turn counted from Send: while running, the earlier of the turn's own start and Send
/// moved onto the session's clock (`clockOffsetMs` is this computer's clock minus the session's); while the pending
/// first prompt still waits for `turn_started`, its local `at` (which `sentHeader` reads for "Working for") is set to
/// Send so the line never drops to 0s before the turn opens; once the turn ended, its summary's time runs from Send
/// too, so "Worked for" says what the person waited.
export function withCloudStartClock<R extends ClockedRow, T extends ClockedSnapshot<R>>(
  snapshot: T,
  clock: CloudStartClock | undefined,
): T {
  if (!clock || snapshot.sessionId !== clock.sessionId) return snapshot;
  const sent = clock.startedAt - (snapshot.clockOffsetMs ?? 0);
  const over = clock.ended === true || clock.summaryId !== undefined;
  if (over || (clock.worked && !snapshot.isWorking)) {
    // A later turn runs on its own clock; only the first turn's summary is this start's.
    // The turn's end and this render can be one snapshot: time its summary now, as `cloudStartClockKept` will.
    const ended =
      clock.summaryId !== undefined || snapshot.isWorking
        ? clock
        : clockEndedAt(clock, lastEndedSummary(snapshot.rows) ?? { kind: "", at: 0 }, snapshot.clockOffsetMs);
    if (!ended.summaryId || ended.durationMs === undefined || !snapshot.rows) return snapshot;
    const rows = withSummaryTimed(snapshot.rows, ended.summaryId, ended.durationMs);
    return rows === snapshot.rows ? snapshot : { ...snapshot, rows };
  }
  if (snapshot.isWorking) {
    if (snapshot.turnStartedAtMs !== undefined && snapshot.turnStartedAtMs <= sent) return snapshot;
    return { ...snapshot, turnStartedAtMs: sent };
  }
  if (!snapshot.rows || snapshot.rows.some((row) => row.kind === "turnSummary")) return snapshot;
  let changed = false;
  const rows = snapshot.rows.map((row) => {
    if (row.kind !== "user" || row.pending !== true || row.failed || row.at <= clock.startedAt) return row;
    changed = true;
    return { ...row, at: clock.startedAt };
  });
  return changed ? { ...snapshot, rows } : snapshot;
}

const CLOCKS_KEY = "cmux.acpmux.cloudStartClocks";
/// The chats whose first turn's time is kept; the oldest goes first.
const MAX_CLOCKS = 50;
type ClockStore = Pick<Storage, "getItem" | "setItem">;

function pageStore(): ClockStore | undefined {
  try {
    return globalThis.localStorage;
  } catch {
    return undefined;
  }
}

function readClocks(store: ClockStore | undefined): CloudStartClock[] {
  try {
    const kept: unknown = JSON.parse(store?.getItem(CLOCKS_KEY) ?? "[]");
    if (!Array.isArray(kept)) return [];
    return kept.filter(
      (clock): clock is CloudStartClock =>
        typeof clock?.sessionId === "string" &&
        typeof clock.startedAt === "number" &&
        Number.isFinite(clock.startedAt) &&
        typeof clock.summaryId === "string" &&
        typeof clock.durationMs === "number" &&
        Number.isFinite(clock.durationMs),
    );
  } catch {
    return [];
  }
}

/// Keeps a clock whose first turn ended (`summaryId`), so a reloaded page still times that turn from Send. A
/// missing or blocked store only means the summary's own time after a reload.
export function keepCloudStartClock(clock: CloudStartClock | undefined, store = pageStore()): void {
  if (!clock?.summaryId || clock.durationMs === undefined || !store) return;
  try {
    const kept = readClocks(store);
    if (kept.some((other) => other.sessionId === clock.sessionId && other.summaryId === clock.summaryId)) return;
    const next = [...kept.filter((other) => other.sessionId !== clock.sessionId), clock].slice(-MAX_CLOCKS);
    store.setItem(CLOCKS_KEY, JSON.stringify(next));
  } catch {
    // Nothing kept: the summary shows its own time after a reload.
  }
}

/// The kept clock of chat `sessionId`, if its first turn's time was kept (`keepCloudStartClock`).
export function keptCloudStartClock(sessionId: string | undefined, store = pageStore()): CloudStartClock | undefined {
  if (!sessionId) return undefined;
  const clock = readClocks(store).find((other) => other.sessionId === sessionId);
  return clock && { ...clock, worked: true, ended: true };
}
