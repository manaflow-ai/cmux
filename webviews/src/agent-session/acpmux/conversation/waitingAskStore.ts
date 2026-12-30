// The questions an agent asked the person that still wait on them (turns.ts `waitingAsks`), pinned in
// the bottom stack above the composer (PendingAsks.tsx) once another turn came after them, until the
// person answers one, says anything at all, or dismisses it. Leo, 2026-11-06, on a question another
// agent's message pushed out of reach: "we want to keep these things rendered, and perhaps persistent
// at the bottom, or perhaps at the side."
//
// A dismissal is the person's own choice for this device, kept by chat in local storage so a reload
// keeps it; the card in the transcript stays answerable. Bounded: the newest DISMISSED_CAP per chat
// and CHATS_CAP chats.
import type { AcpmuxRow } from "../model";
import { answerOf } from "./nextStepAsk";

const STORAGE_KEY = "cmux.agentPane.dismissedAsks.v1";
const DISMISSED_CAP = 50;
const CHATS_CAP = 100;

type Stored = Record<string, string[]>;

/// What names a card across a reload: its turn's time and its question. Row ids of prompts this pane
/// sent differ once the chat is read back, so the id is not it.
export const askKey = (row: AcpmuxRow) => `${row.at}\u0000${row.nextStep?.ask.question ?? ""}`;

/// The dismissals as this page last read or wrote them: a page without local storage (or one that
/// refuses a write) keeps them here, so a second dismissal never brings the first back.
let memory: Stored | undefined;
const EMPTY_DISMISSED: ReadonlySet<string> = new Set();
const dismissedSets = new Map<string, ReadonlySet<string>>();

function loadMemory(): Stored {
  if (memory) return memory;
  try {
    const parsed: unknown = JSON.parse(globalThis.localStorage?.getItem(STORAGE_KEY) ?? "{}");
    memory = parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as Stored) : {};
  } catch {
    memory = {};
  }
  return memory;
}

/// The cards the person dismissed in chat `sessionId`.
export function dismissedAsks(sessionId: string | undefined): ReadonlySet<string> {
  if (!sessionId) return EMPTY_DISMISSED;
  const cached = dismissedSets.get(sessionId);
  if (cached) return cached;
  const keys = loadMemory()[sessionId];
  if (!Array.isArray(keys) || keys.length === 0) return EMPTY_DISMISSED;
  let set: Set<string> | undefined;
  for (let i = 0; i < keys.length; i += 1) {
    const key = keys[i];
    if (typeof key === "string") {
      if (!set) set = new Set();
      set.add(key);
    }
  }
  if (!set) return EMPTY_DISMISSED;
  dismissedSets.set(sessionId, set);
  return set;
}

/// Records the dismissal of card `key` in chat `sessionId`; returns the chat's dismissed cards now.
export function dismissAsk(sessionId: string | undefined, key: string): ReadonlySet<string> {
  if (!sessionId) return new Set([key]);
  const stored = loadMemory();
  const prev = stored[sessionId];
  const kept: string[] = [];
  if (Array.isArray(prev)) {
    for (let i = 0; i < prev.length; i += 1) {
      const entry = prev[i]!;
      if (entry !== key) kept.push(entry);
    }
  }
  kept.push(key);
  const keys = kept.length > DISMISSED_CAP ? kept.slice(kept.length - DISMISSED_CAP) : kept;
  delete stored[sessionId];
  const chatIds = Object.keys(stored);
  if (chatIds.length > CHATS_CAP - 1) {
    const excess = chatIds.length - (CHATS_CAP - 1);
    for (let i = 0; i < excess; i += 1) {
      const stale = chatIds[i]!;
      delete stored[stale];
      dismissedSets.delete(stale);
    }
  }
  stored[sessionId] = keys;
  const nextSet: ReadonlySet<string> = new Set(keys);
  dismissedSets.set(sessionId, nextSet);
  try {
    const store = globalThis.localStorage;
    const raw = JSON.stringify(stored);
    if (store && store.getItem(STORAGE_KEY) !== raw) store.setItem(STORAGE_KEY, raw);
  } catch {
    // A full or blocked store keeps the dismissal for this page only.
  }
  return nextSet;
}

/// `asks` without the ones the person dismissed; the same list when none was.
export function shownAsks(asks: readonly AcpmuxRow[], dismissed: ReadonlySet<string>): readonly AcpmuxRow[] {
  if (!dismissed.size) return asks;
  let shown: AcpmuxRow[] | undefined;
  for (let i = 0; i < asks.length; i += 1) {
    const row = asks[i]!;
    if (dismissed.has(askKey(row))) {
      if (!shown) shown = asks.slice(0, i);
    } else if (shown) {
      shown.push(row);
    }
  }
  return shown ?? asks;
}

/// Which card an answer was for. With several questions waiting, "Yes" clicked on an older card
/// reads the same as "Yes" for the newest, so the click records its card here before it sends; the
/// person's prompt with that text, sent from then on, settles that card and no other (turns.ts
/// `settleNextSteps`). Kept in local storage so a reload settles the same card; bounded to the
/// newest CLAIMS_CAP. A typed answer, or one from another device, has no claim and settles as before.
export type AnswerClaim = { key: string; text: string; at: number };

const CLAIMS_KEY = "cmux.agentPane.answerClaims.v1";
const CLAIMS_CAP = 100;
/// How much earlier than the click a prompt's own time may read: its row is stamped by acpmux's
/// clock, which the pane's can trail.
export const CLAIM_SLACK_MS = 60_000;

let claims: AnswerClaim[] | undefined;
let claimsByKey: Map<string, AnswerClaim> | undefined;

function readClaims(): AnswerClaim[] {
  if (claims) return claims;
  const loaded: AnswerClaim[] = [];
  const index = new Map<string, AnswerClaim>();
  try {
    const parsed: unknown = JSON.parse(globalThis.localStorage?.getItem(CLAIMS_KEY) ?? "[]");
    if (Array.isArray(parsed)) {
      for (let i = 0; i < parsed.length; i += 1) {
        const entry = parsed[i] as Partial<AnswerClaim> | null | undefined;
        if (entry && typeof entry.key === "string" && typeof entry.text === "string" && typeof entry.at === "number") {
          const claim = entry as AnswerClaim;
          loaded.push(claim);
          index.set(claim.key, claim);
        }
      }
    }
  } catch {
    // Malformed or blocked storage starts empty.
  }
  claims = loaded;
  claimsByKey = index;
  return loaded;
}

/// The claim of card `key`, if an answer was sent from it.
export function answerClaim(key: string): AnswerClaim | undefined {
  readClaims();
  return claimsByKey!.get(key);
}

/// Records that `text` was sent as the answer to card `key`, now.
export function claimAnswer(key: string, text: string, at = Date.now()): void {
  const list = readClaims();
  const index = claimsByKey!;
  if (index.has(key)) {
    let write = 0;
    for (let i = 0; i < list.length; i += 1) {
      const entry = list[i]!;
      if (entry.key !== key) list[write++] = entry;
    }
    list.length = write;
  }
  const nextClaim: AnswerClaim = { key, text, at };
  list.push(nextClaim);
  index.set(key, nextClaim);
  if (list.length > CLAIMS_CAP) {
    const excess = list.length - CLAIMS_CAP;
    for (let i = 0; i < excess; i += 1) {
      const evicted = list[i]!;
      if (index.get(evicted.key) === evicted) index.delete(evicted.key);
    }
    list.splice(0, excess);
  }
  try {
    const store = globalThis.localStorage;
    const raw = JSON.stringify(list);
    if (store && store.getItem(CLAIMS_KEY) !== raw) store.setItem(CLAIMS_KEY, raw);
  } catch {
    // A full or blocked store keeps the claim for this page only.
  }
}

/// Forgets the claims and dismissals read so far, and the answers given (tests, a storage swap).
export function resetAnswerClaims(): void {
  claims = undefined;
  claimsByKey = undefined;
  memory = undefined;
  dismissedSets.clear();
  answerStates.clear();
  answered = EMPTY_DISMISSED;
}

/// The person's words in a prompt a card sent (nextStepAsk.ts `answerPrompt`): the answer they
/// clicked, without its quote of the ask, for a line that shows the prompt as one line (the queue
/// row behind a running turn). Undefined for any other prompt. Read from the claims, so a reload
/// still reads it. Leo, 2026-11-17, on the queue row that showed "> Claude Code: [physical] Plug
/// your iPhone...": "after i click the behaviour is very weird".
const QUOTE_LEAD_RE = /^\s{0,3}>/;

export function claimedReply(prompt: string): string | undefined {
  if (!QUOTE_LEAD_RE.test(prompt)) return undefined;
  const all = readClaims();
  for (let index = all.length - 1; index >= 0; index -= 1) {
    const { key, text } = all[index]!;
    const question = key.slice(key.indexOf("\u0000") + 1);
    if (question && answerOf(question, prompt) === text) return text;
  }
  return undefined;
}

/// An answer from a card, by the card's key: the copy in the transcript and the pinned copy are the
/// same question, so a click on one answers both, and a failure shows on both. `sending` is the
/// answer's label while it goes, `sent` once it went (it may wait in the queue behind a running
/// turn, where no prompt row settles the card yet); `failed` that the last one did not, and `typed`
/// the words of a typed answer that failed, which a copy that left while it went gets back.
export type AnswerState = { sending?: string; sent?: string; failed?: boolean; typed?: string };
const answerStates = new Map<string, AnswerState>();
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
const keyedListeners = new Map<string, Set<() => void>>();
const keyedSnapshots = new Map<string, (() => void)[]>();
const IDLE: AnswerState = {};

export const answerState = (key: string): AnswerState => answerStates.get(key) ?? IDLE;

/// The answer a card gave from this page, on its way or sent: the card draws it answered from the
/// click on, and its pinned and hat copies leave in the same frame.
export const givenAnswer = (state: AnswerState): string | undefined =>
  state.failed ? undefined : (state.sending ?? state.sent);

let answered: ReadonlySet<string> = EMPTY_DISMISSED;

/// The keys of the cards answered from this page (`givenAnswer`); a new set on each change.
export const answeredAsks = (): ReadonlySet<string> => answered;

export function setAnswerState(key: string, state: AnswerState): void {
  if (!state.sending && !state.sent && !state.failed) answerStates.delete(key);
  else answerStates.set(key, state);
  // Only this key can change membership. Keep the existing snapshot and avoid walking
  // retained answers when a send settles or a failed answer's draft changes.
  const nowAnswered = givenAnswer(answerState(key)) !== undefined;
  if (answered.has(key) !== nowAnswered) {
    const next = new Set(answered);
    if (nowAnswered) next.add(key);
    else next.delete(key);
    answered = next;
  }
  const keyed = keyedListeners.get(key);
  if (keyed) {
    const ksize = keyed.size;
    if (ksize === 1) {
      for (const listener of keyed) {
        listener();
        break;
      }
    } else if (ksize > 1) {
      let ksnap = keyedSnapshots.get(key);
      if (!ksnap) {
        ksnap = Array.from(keyed);
        keyedSnapshots.set(key, ksnap);
      }
      for (let i = 0; i < ksnap.length; i += 1) ksnap[i]!();
    }
  }
  const size = listeners.size;
  if (size === 1) {
    for (const listener of listeners) {
      listener();
      break;
    }
  } else if (size > 1) {
    if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
    const snap = listenersSnapshot;
    for (let i = 0; i < snap.length; i += 1) snap[i]!();
  }
}

/// `dismissed` with the cards answered from this page: what the pinned asks and the hat leave out.
export function withAnswered(dismissed: ReadonlySet<string>, given: ReadonlySet<string>): ReadonlySet<string> {
  if (!given.size) return dismissed;
  if (!dismissed.size) return given;
  const merged = new Set(dismissed);
  for (const key of given) merged.add(key);
  return merged;
}

/// With a key, only that answer's changes wake the listener; without one, every update does.
export function subscribeAnswers(listener: () => void, key?: string): () => void {
  if (key === undefined) {
    listeners.add(listener);
    listenersSnapshot = null;
    return () => {
      if (listeners.delete(listener)) listenersSnapshot = null;
    };
  }
  let keyed = keyedListeners.get(key);
  if (!keyed) {
    keyed = new Set<() => void>();
    keyedListeners.set(key, keyed);
  }
  keyed.add(listener);
  keyedSnapshots.delete(key);
  return () => {
    if (keyed.delete(listener)) keyedSnapshots.delete(key);
    if (keyed.size === 0 && keyedListeners.get(key) === keyed) keyedListeners.delete(key);
  };
}

/// The asks stack above the composer: whether it shows, and whether it holds the keys the composer
/// would otherwise hand on (an empty ⌘↩ to the waiting card, the Home lists' shortcuts). A live ask
/// (trust, a permission, a secret, a tool card) holds them; pinned questions only show, since
/// their newest takes the empty ⌘↩ itself. An ask that is folding out (`folding`, the trust question
/// once answered) still shows until its fold ends, and holds nothing; `leaving` says it is all the
/// stack still shows, so the stack goes with it (bottomStack.css).
export const bottomAsks = (live: boolean, pinned: number, folding = false) => ({
  shows: live || pinned > 0 || folding,
  holdsKeys: live,
  leaving: folding && !live && pinned === 0,
});
