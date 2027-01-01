import { CLOUD_CHAT_NOT_SHOWN, type CloudStartProgress } from "./cloudStartProgress";
import { subscribePageVisibilityWake } from "../../ui/pageVisibilityWake";
import { isPageHidden } from "../../ui/visibleInterval";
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
  rows: readonly { kind: string; at: number; text?: unknown }[];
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
  const { signingIn: _signingIn, stalled: _stalled, ...rest } = current;
  return { ...rest, opened: true, advancedAt: now };
}

const NOOP = () => undefined;

/// Whether the Cloud chat's first page is drawn: its session, with a row that is not only a notice.
export function cloudChatFirstPage(view: CloudStartOpenedView): boolean {
  if (!view.sessionId) return false;
  const rows = view.rows;
  for (let i = 0; i < rows.length; i += 1) {
    if (rows[i]!.kind !== "notice") return true;
  }
  return false;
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
  let noticeText: string | undefined;
  if (!view.hostError) {
    const rows = view.rows;
    for (let i = 0; i < rows.length; i += 1) {
      const row = rows[i]!;
      if (row.kind === "notice" && row.at >= since && typeof row.text === "string" && row.text) {
        noticeText = row.text;
        break;
      }
    }
  }
  const message = view.hostError || noticeText;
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

/// The page as the show timer reads it: whether it is hidden, and a call when that changes (returns its removal).
export type CloudChatShowPage = { hidden(): boolean; onChange(run: () => void): () => void };
const documentPage: CloudChatShowPage = {
  hidden: () => typeof document !== "undefined" && isPageHidden(document),
  onChange: (run) => subscribePageVisibilityWake(run),
};

/// Arms the show timer for an opened start: `fire(key)` runs CLOUD_CHAT_SHOW_MS after the open (`advancedAt`). Any
/// other start arms nothing. Returns the disarm; the caller re-arms on each new `start`.
///
/// A hidden page is never timed: it draws nothing until it is shown again (direct.ts `waitForShow`: the first
/// snapshot waits for the show), so a start sent from a tab the person then left (another tab, another app over
/// the window) had its chat open and answered on the machine while this card said it "didn't open in this tab"
/// (seen on a dev build, 2026-12-07: reply in 17.6 s, card a minute after Send, Retry showed the whole chat). The
/// minute is counted from the open or from the page's last show, whichever is later.
export function watchCloudChatShow(
  start: CloudStartProgress | undefined,
  fire: (key: string) => void,
  ms: number = CLOUD_CHAT_SHOW_MS,
  schedule: (run: () => void, ms: number) => () => void = (run, after) => {
    const timer = setTimeout(run, after);
    return () => clearTimeout(timer);
  },
  now: number = Date.now(),
  page: CloudChatShowPage = documentPage,
): () => void {
  if (!start?.opened || start.state !== "starting") return NOOP;
  const key = start.key;
  let disarm: (() => void) | undefined;
  const arm = (left: number) => {
    disarm?.();
    disarm = page.hidden()
      ? undefined
      : schedule(() => {
          disarm = undefined;
          // Hidden without a word of it (a throttled timer run late): the next show starts the minute.
          if (!page.hidden()) fire(key);
        }, left);
  };
  arm(start.advancedAt === undefined ? ms : Math.max(0, start.advancedAt + ms - now));
  const unwatch = page.onChange(() => arm(ms));
  return () => {
    disarm?.();
    disarm = undefined;
    unwatch();
  };
}

/// The start's clock, carried into the Cloud chat it opened. The card counts from Send across its stages ("Starting
/// Cloud machine", then "Starting Claude"), but the chat's "Working for" counted from the pending prompt's send or
/// the agent's own `turn_started` on the machine, so the line went back to 0s at the hand-off. The chat's first turn
/// now counts from Send too, until it ends or the pane shows another chat. `startedAt` is this computer's clock
/// (Date.now at Send).
export type CloudStartClock = { sessionId: string; startedAt: number; worked?: boolean };

/// The clock to carry from start `start` as its card goes for the chat's first page (`cloudChatFirstPage`), if any.
export function cloudStartClockFor(
  start: CloudStartProgress | undefined,
  view: CloudStartOpenedView & { isWorking?: boolean },
): CloudStartClock | undefined {
  if (!start?.opened || start.state !== "starting" || start.startedAt === undefined) return undefined;
  if (!view.sessionId || !cloudChatFirstPage(view)) return undefined;
  // A first turn that already ended before the page drew needs no clock and must not leak onto the next turn.
  if (!view.isWorking) {
    for (let i = 0; i < view.rows.length; i += 1) {
      if (view.rows[i]!.kind === "turnSummary") return undefined;
    }
  }
  const clock: CloudStartClock = { sessionId: view.sessionId, startedAt: start.startedAt };
  if (view.isWorking) clock.worked = true;
  return clock;
}

type ClockedRow = { kind: string; at: number; pending?: boolean; failed?: boolean };
export type ClockedSnapshot<R extends ClockedRow = ClockedRow> = {
  sessionId?: string;
  isWorking: boolean;
  turnStartedAtMs?: number;
  clockOffsetMs?: number;
  rows?: readonly R[];
};

/// The carried clock as the chat stands now: dropped once its first turn ended or the pane shows another chat;
/// marked `worked` once that turn runs. Returns `clock` itself when nothing changed.
export function cloudStartClockKept(
  clock: CloudStartClock | undefined,
  view: Pick<ClockedSnapshot, "sessionId" | "isWorking">,
): CloudStartClock | undefined {
  if (!clock) return clock;
  if (view.sessionId !== clock.sessionId) return undefined;
  if (clock.worked && !view.isWorking) return undefined;
  return view.isWorking && !clock.worked ? { ...clock, worked: true } : clock;
}

/// The snapshot with its first turn counted from Send: while running, the earlier of the turn's own start and Send
/// moved onto the session's clock (`clockOffsetMs` is this computer's clock minus the session's); while the pending
/// first prompt still waits for `turn_started`, its local `at` (which `sentHeader` reads for "Working for") is set to
/// Send so the line never drops to 0s before the turn opens.
export function withCloudStartClock<R extends ClockedRow, T extends ClockedSnapshot<R>>(
  snapshot: T,
  clock: CloudStartClock | undefined,
): T {
  if (!clock || snapshot.sessionId !== clock.sessionId) return snapshot;
  if (snapshot.isWorking) {
    const sent = clock.startedAt - (snapshot.clockOffsetMs ?? 0);
    if (snapshot.turnStartedAtMs !== undefined && snapshot.turnStartedAtMs <= sent) return snapshot;
    return { ...snapshot, turnStartedAtMs: sent };
  }
  const existing = snapshot.rows;
  if (clock.worked || !existing) return snapshot;
  for (let i = 0; i < existing.length; i += 1) {
    if (existing[i]!.kind === "turnSummary") return snapshot;
  }
  let rows: R[] | undefined;
  for (let i = 0; i < existing.length; i += 1) {
    const row = existing[i]!;
    if (row.kind === "user" && row.pending === true && !row.failed && row.at > clock.startedAt) {
      if (rows === undefined) rows = existing.slice(0, i);
      rows.push({ ...row, at: clock.startedAt });
    } else if (rows !== undefined) {
      rows.push(row);
    }
  }
  return rows !== undefined ? { ...snapshot, rows } : snapshot;
}
