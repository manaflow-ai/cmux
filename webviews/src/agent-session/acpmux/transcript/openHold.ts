// A short cut chat's first paint waits for the read that says whether its rows rest at the top or foot.
//
// An open draws the chat's newest page (direct.ts FIRST_PAGE_BYTES, 16 KB). When that page is shorter
// than the view and older turns remain to load, where the rows belong is not known yet: a chat that
// fills the view ends at the foot with history above it, while a short chat (2-3 turns whose whole
// height fits in the view once a >16 KB file read folds) belongs at the top. Drawing at the foot at
// once either dropped the rows to the top when history landed, or (#69184) left every short cut chat
// glued to the bottom with a large empty band above it.
//
// Holding such an open out of sight while `checkOlder` fetches the fill page lets short chats paint
// once at the top with zero jump. Chats that already have zero older turns (brand-new or 1-turn chats
// whose `canLoadOlder` is only pre-turn metadata), chats whose rows already fill the view, chats with
// many unloaded turns guaranteed to overflow, and running turns never hold. A read slower than
// `OPEN_HOLD_MS` releases to the foot.
//
// Decided once per shown chat and remembered per `sessionId` so later switches paint immediately.

/// The longest an open's rows stay out of sight for the older fill read: past it they show at the foot.
export const OPEN_HOLD_MS = 2500; // motion-allow: a load deadline, not an animation

/// At least this many known unloaded turns is guaranteed to overflow the viewport even if each turn is
/// one short line, so the open never waits to prove it belongs at the foot.
export const DEFINITELY_OVERFLOWS_UNLOADED = 10;

export type OpenHold = {
  sessionId: string;
  /// `held`: rows placed and requesting fill history, kept out of sight. `shown`: decided for this show.
  phase: "held" | "shown";
};

export type OpenHoldInput = {
  sessionId: string | undefined;
  rowCount: number;
  /// Available viewport height above the dock; 0 while unmeasured.
  viewHeight: number;
  /// Loaded rows' height, without room held above them.
  rowsHeight: number;
  /// True only when older user turns may still remain (false when `canLoadOlder` is only pre-turn metadata).
  olderTurnsToLoad: boolean;
  /// Known unloaded turn count when available (`earlier.length` or `promptCount - loaded`); `undefined` if unknown.
  knownUnloaded: number | undefined;
  /// A running turn paints immediately so live output is never hidden behind a load hold.
  working: boolean;
};

const rests = new Map<string, "top" | "foot">();
const RESTS_MAX = 512;

function rememberRest(sessionId: string, at: "top" | "foot"): void {
  if (rests.get(sessionId) === at) return;
  rests.delete(sessionId);
  rests.set(sessionId, at);
  if (rests.size > RESTS_MAX) rests.delete(rests.keys().next().value!);
}

/// `sessionId`'s hold timed out: show at the foot now and on later opens in this page.
export function openHoldRanOut(sessionId: string): OpenHold {
  rememberRest(sessionId, "foot");
  return { sessionId, phase: "shown" };
}

/// True if `sessionId` was already seen whole and shorter than the view.
export const openRestsAtTop = (sessionId: string | undefined): boolean =>
  sessionId !== undefined && rests.get(sessionId) === "top";

/// For tests.
export const forgetOpenHolds = (): void => rests.clear();

/// Next hold state after a layout pass; returns `state` unchanged by identity when nothing moved.
export function openHoldNext(state: OpenHold | undefined, input: OpenHoldInput): OpenHold | undefined {
  const { sessionId } = input;
  if (sessionId === undefined) return state;
  const same = state?.sessionId === sessionId ? state : undefined;
  if (input.rowCount === 0 || input.viewHeight <= 0) return same ?? state;
  const fills = input.rowsHeight >= input.viewHeight - 0.5;
  const guaranteedOverflow = input.knownUnloaded !== undefined && input.knownUnloaded >= DEFINITELY_OVERFLOWS_UNLOADED;
  if ((fills || guaranteedOverflow) && input.olderTurnsToLoad) rememberRest(sessionId, "foot");
  if (same?.phase === "shown") return same;
  if (input.olderTurnsToLoad && !fills && !guaranteedOverflow && !input.working && !rests.has(sessionId))
    return same ?? { sessionId, phase: "held" };
  if (!input.olderTurnsToLoad && !fills) rememberRest(sessionId, "top");
  return { sessionId, phase: "shown" };
}

/// Whether `sessionId`'s rows are held out of sight waiting for the older fill read.
export const openHeld = (state: OpenHold | undefined, sessionId: string | undefined): boolean =>
  sessionId !== undefined && state?.sessionId === sessionId && state.phase === "held";

/// Whether `sessionId`'s resting position has been shown.
export const openShown = (state: OpenHold | undefined, sessionId: string | undefined): boolean =>
  sessionId !== undefined && state?.sessionId === sessionId && state.phase === "shown";
