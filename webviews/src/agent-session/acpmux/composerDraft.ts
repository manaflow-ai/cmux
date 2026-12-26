import { useSyncExternalStore } from "react";
import { holdWebSwap } from "../../pages/shared/webSwap";
import wakeStateContract from "../../../../schemas/agent-pane/wake-state.json";

/**
 * A new chat's inherited draft (a terminal selection, a page's URL), or undefined when
 * the handshake carries none. It is shown in the composer, never sent by itself.
 */
export function composerDraft(draft: unknown): string | undefined {
  return typeof draft === "string" && draft.trim() ? draft : undefined;
}

function daemonDraft(result: unknown): string | undefined {
  if (result && typeof result === "object" && "draft" in result) {
    return composerDraft((result as { draft?: unknown }).draft);
  }
  return composerDraft(result);
}

/**
 * The prompt once a saved draft (acpmux's, the tab's kept unsent text, the page's remount cache)
 * meets text the composer already holds, typed before this page ever read the chat's draft (the
 * only time two texts are merged; after that read the one rule of `hydratedDraft` applies). Nothing
 * is lost and nothing is doubled: an empty side gives way to the other, and two different texts are
 * both kept, the saved draft first and the typed text after it. Dedupe is exact only: the same text,
 * or a text that is already this merge's result (`saved` + blank line + more, or the reverse). Never
 * by substring: a saved "bug" and a typed "debugging" are two drafts, and both stay. The order is
 * `ComposerHandle.restore`'s (what comes back goes first): the caret stays at the end of what the
 * person is typing, so their next key lands where they expect.
 */
export function mergedDraft(typed: string, saved: string | undefined): string {
  if (!saved?.trim()) return typed;
  if (!typed.trim()) return saved;
  if (typed === saved) return typed;
  // Already this merge's result (a second load, a remount cache, the host's own merge).
  if (typed.startsWith(`${saved}${DRAFT_SEPARATOR}`)) return typed;
  if (saved.endsWith(`${DRAFT_SEPARATOR}${typed}`)) return saved;
  return `${saved}${DRAFT_SEPARATOR}${typed}`;
}

/**
 * The prompt once a prompt comes back into it (`ComposerHandle.restore`: a send that failed or was
 * refused, one taken back from the queue, one a hold gives back): `back` goes first, or after what
 * the prompt holds when `behind`. The same rule as `mergedDraft`, so a prompt that is already there
 * is never doubled. Before, a send that failed while the chat loaded came back ahead of the same
 * text the draft had already put in the prompt, and the draft was saved twice over (Mango,
 * 2026-11-24: "big disaster in Mango! i had a draft too that i wanted to send :(").
 */
export function restoredPrompt(typed: string, back: string, behind = false): string {
  return behind ? mergedDraft(back, typed) : mergedDraft(typed, back);
}

/** What goes between a saved draft and text typed after it (`mergedDraft`). */
const DRAFT_SEPARATOR = "\n\n";

/**
 * What the composer does when acpmux's draft read answers (`readDurableDraftState`). One rule:
 * once the person touched this chat's prompt (`local`: an edit or a send, in this mount or an
 * earlier one, or a write still queued or unanswered), what the page holds is the draft, and
 * acpmux's is never merged into it. The one exception is text typed before this page ever read the
 * chat's draft (`read` false: the chat still loading after a launch or reload): that text was not
 * built on acpmux's, so both are kept (`mergedDraft`), unless the person already sent it.
 * Untouched, with nothing on its way, acpmux's draft fills the prompt; on the page's first read
 * whatever the prompt holds (the remount cache, an inherited draft) is kept beside it.
 * `text` is the prompt to show, `shown` whether it differs from the editor, and `write` whether it
 * goes to acpmux. Drafts are merged and written whole; transport framing is responsible for moving
 * large values without imposing a user-facing ceiling.
 */
export function hydratedDraft(input: {
  current: string;
  restored: string | undefined;
  /** This page read the chat's acpmux draft before (in this mount or an earlier one). */
  read: boolean;
  /** The person edited the prompt since the last settled read. */
  edited: boolean;
  /** The person sent from the prompt since the last settled read. */
  sent: boolean;
  /** A write of this page's is queued or unanswered. */
  pendingWrite: boolean;
}): { text: string; shown: boolean; write: boolean } {
  const { current, restored, read, edited, pendingWrite } = input;
  const sent = input.sent;
  // The prompt as it is; it goes to acpmux when acpmux holds something else and nothing is on its way.
  const keep = () => ({
    text: current,
    shown: false,
    write: !pendingWrite && current !== (restored ?? ""),
  });
  const merge = () => {
    const text = mergedDraft(current, restored);
    return {
      text,
      shown: text !== current,
      write: text !== (restored ?? "") && Boolean(text.trim()),
    };
  };
  if (edited || sent || pendingWrite) {
    if (sent || pendingWrite || read || !restored) return keep();
    return merge();
  }
  if (read) {
    const text = restored ?? "";
    return { text, shown: text !== current, write: false };
  }
  return restored ? merge() : keep();
}

const PERSISTED_DRAFT_PREFIX = "cmux.acpmux.composer-draft.";

type DraftAction = (params: Record<string, unknown>) => Promise<unknown>;

const DRAFT_ACTIONS_CHANGED = "cmux.acpmux.actions-changed";
const draftActionSubscribers = new Set<() => void>();
let draftActionsVersion = 0;
let draftWriteSequence = 0;
let flushingDraftWrites = false;
// The drain running now (while `flushingDraftWrites`), so a quit can wait for it (settlePendingDraftWrites).
let draftDrain: Promise<void> | undefined;
// The newest text this page handed to acpmux, by session: a quit compares the editor's value with
// it, so text acpmux already holds is not written again over another pane's newer edit. An entry
// goes when its composer leaves the chat or closes (forgetQueuedDraft), or the draft is cleared, so
// the map holds at most one entry per open composer.
const lastQueuedDraft = new Map<string, string>();
// The newest text known to be held by or queued for acpmux per session (including `""`), so
// redundant identical `_acpmux/draft_set` writes (e.g. repeated clears or untouched switches) are
// skipped. Cleared on write failure or when leaving the session (`forgetQueuedDraft`).
const lastSyncedDraft = new Map<string, string>();
const pendingDraftWrites = new Map<string, DraftWrite>();
// Typing writes debounced before hitting `_acpmux/draft_set` (localStorage is already updated
// synchronously; blur/switch/hide/quit/web-swap flush immediately).
type ScheduledDraftWrite = {
  sessionId: string;
  text: string;
  timer: ReturnType<typeof setTimeout>;
  firstAt: number;
};
const scheduledDraftWrites = new Map<string, ScheduledDraftWrite>();
/** Trailing debounce and max-wait cadence for typed `_acpmux/draft_set` writes. */
export const TYPED_DRAFT_DEBOUNCE_MS = 750;
export const TYPED_DRAFT_MAX_WAIT_MS = 2_000;
// The write sent to acpmux and not yet answered, by session: until acpmux says it holds it, its text
// is newer than any draft a read returns, so a remount's read never merges the older draft into it.
// An entry goes when its answer comes (or it fails and goes back in `pendingDraftWrites`).
const sentDraftWrites = new Map<string, number>();
// WEB-SWAP: a web update's reload waits until acpmux holds every draft (pages/shared/webSwap.ts):
// a reload before a clear lands would bring the old draft back from acpmux. A write that failed or
// timed out stays queued, and each ask retries it, so the hold ends once acpmux answers again. A
// write that timed out and may still land holds it too, but only for `draftWriteLimits.lateHoldMs`
// after it timed out: a request that never answers cannot hold a web update forever. (A reload
// then starts a new connection, which takes the queue from the page's own copy.)
holdWebSwap(() => {
  if (scheduledDraftWrites.size) flushScheduledDraftWrites();
  if (pendingDraftWrites.size && !flushingDraftWrites) flushPendingDraftWrites();
  if (unansweredWrite && Date.now() - unansweredWrite.since >= draftWriteLimits.lateHoldMs) return null;
  return scheduledDraftWrites.size || pendingDraftWrites.size || flushingDraftWrites || unansweredWrite
    ? "composer.draft-unsaved"
    : null;
});

// l10n-allow: a sentinel matched by identity (writeTimedOut); never shown.
const WRITE_TIMED_OUT = new Error("chat.writeDraft timed out");

/** How long one draft write may go unanswered before it counts as failed, and how long after that
 * a web swap still waits in case it lands late (tests change them). */
export const draftWriteLimits = { timeoutMs: Number.POSITIVE_INFINITY, lateHoldMs: 30_000 };

// A write that timed out may still land later. Nothing newer goes through the same connection
// until it answers, so it can never land over a newer draft or a clear, and nothing is replayed.
// It is dropped when the action is replaced (a reconnect: its request went with the old
// connection). Writes on a connection that never answers wait, as they always did; only the
// web-swap hold above is bounded.
let unansweredWrite: { action: DraftAction; since: number } | undefined;
/** A write to acpmux; `generation` is its chat's edit count when it was queued (`settleDraftWrite`). */
type DraftWrite = { sessionId: string; text: string; sequence: number; generation: number };

function writeTimedOut(action: DraftAction, sessionId: string, sequence: number, sent: Promise<unknown>): void {
  const late = { action, since: Date.now() };
  unansweredWrite = late;
  const answered = () => {
    if (unansweredWrite !== late) return;
    unansweredWrite = undefined;
    flushPendingDraftWrites();
  };
  void Promise.resolve(sent).then(() => {
    // It landed: its own retry, still queued, would only land over a later edit.
    const retry = pendingDraftWrites.get(sessionId);
    if (retry?.sequence === sequence) {
      pendingDraftWrites.delete(sessionId);
      settleDraftWrite(retry);
    }
    answered();
  }, answered);
  // Its retry is queued (`pendingDraftWrites`), which keeps the text authoritative meanwhile.
  if (sentDraftWrites.get(sessionId) === sequence) sentDraftWrites.delete(sessionId);
}

/** A draft write waits while its host action is alive; the late hold only protects web swaps. */
function answeredInTime(write: Promise<unknown>): Promise<unknown> {
  if (!Number.isFinite(draftWriteLimits.timeoutMs)) return write;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(WRITE_TIMED_OUT), draftWriteLimits.timeoutMs);
  });
  return Promise.race([write, late]).finally(() => clearTimeout(timer));
}

function pageDraftAction(name: "chat.readDraft" | "chat.writeDraft"): DraftAction | undefined {
  const page = (
    globalThis as typeof globalThis & {
      window?: { cmuxAcpmuxActions?: Record<string, DraftAction> };
    }
  ).window;
  return page?.cmuxAcpmuxActions?.[name];
}

/// Whether the page can read acpmux's drafts now (its client installed the draft actions): before,
/// an unanswered read says nothing about the draft; after, a failed one means acpmux can't say.
export function readsDurableDrafts(): boolean {
  return pageDraftAction("chat.readDraft") !== undefined;
}

function persistedDraftKey(sessionId: string | undefined): string | undefined {
  if (!sessionId?.trim()) return undefined;
  return `${PERSISTED_DRAFT_PREFIX}${encodeURIComponent(sessionId)}`;
}

function draftActionsChanged(): void {
  draftActionsVersion += 1;
  for (const subscriber of draftActionSubscribers) subscriber();
}

function draftActionsChangedAndFlush(): void {
  draftActionsChanged();
}

/** Notifies the composer that the native action map was installed or replaced. */
export function notifyDraftActionsChanged(): void {
  draftActionsChangedAndFlush();
}

/// Calls `listener` each time the native action map is installed or replaced, with no render: the
/// composer reads its chat's draft again then (Composer.tsx), and a drop and its reconnect draw
/// nothing in it. Returns the unsubscribe. The page's event listener stays while any subscriber does
/// (one subscriber's unsubscribe removed it for all before).
export function onDraftActionsChanged(listener: () => void): () => void {
  const page = (globalThis as typeof globalThis & { window?: Window }).window;
  if (!draftActionSubscribers.size) page?.addEventListener(DRAFT_ACTIONS_CHANGED, draftActionsChangedAndFlush);
  const subscriber = () => listener();
  draftActionSubscribers.add(subscriber);
  return () => {
    draftActionSubscribers.delete(subscriber);
    if (!draftActionSubscribers.size) page?.removeEventListener(DRAFT_ACTIONS_CHANGED, draftActionsChangedAndFlush);
  };
}

/** Re-renders a component when a reconnect installs the native action map. */
export function useDraftActionsVersion(): number {
  return useSyncExternalStore(
    onDraftActionsChanged,
    () => draftActionsVersion,
    () => 0,
  );
}

async function flushDraftWrites(): Promise<void> {
  if (flushingDraftWrites || !pageDraftAction("chat.writeDraft")) return;
  flushingDraftWrites = true;
  try {
    while (pendingDraftWrites.size) {
      const action = pageDraftAction("chat.writeDraft");
      if (!action) break;
      if (unansweredWrite?.action !== action) unansweredWrite = undefined;
      // A write that timed out may still land: anything newer waits for its answer (writeTimedOut).
      if (unansweredWrite) break;
      const next = pendingDraftWrites.entries().next().value as [string, DraftWrite] | undefined;
      if (!next) break;
      const [sessionId, write] = next;
      pendingDraftWrites.delete(sessionId);
      sentDraftWrites.set(sessionId, write.sequence);
      let sent: Promise<unknown> | undefined;
      try {
        sent = action({ sessionId: write.sessionId, text: write.text });
        // A write that never answers would keep this drain, and the web-swap hold, forever.
        await answeredInTime(sent);
        if (sentDraftWrites.get(sessionId) === write.sequence) sentDraftWrites.delete(sessionId);
        settleDraftWrite(write);
      } catch (error) {
        if (sentDraftWrites.get(sessionId) === write.sequence) sentDraftWrites.delete(sessionId);
        if (lastSyncedDraft.get(sessionId) === write.text) lastSyncedDraft.delete(sessionId);
        if (error === WRITE_TIMED_OUT && sent) writeTimedOut(action, sessionId, write.sequence, sent);
        // A disconnect can invalidate the action while it is in flight, or it never answers. Keep
        // the newest value for the next try, while preserving a later keystroke already in the queue.
        const current = pendingDraftWrites.get(sessionId);
        if (!current || current.sequence === write.sequence) pendingDraftWrites.set(sessionId, write);
        break;
      }
    }
  } finally {
    flushingDraftWrites = false;
  }
}

// A running drain picks up every write queued before its loop ends: the loop re-reads the queue after
// each answer, and `flushingDraftWrites` clears in the same turn the loop sees it empty. So a write
// either joins the running drain or starts a new one; none waits for a drain that already finished.
function drainDraftWrites(): Promise<void> {
  if (!flushingDraftWrites) draftDrain = flushDraftWrites();
  return draftDrain ?? Promise.resolve();
}

/** Flushes writes after the composer has completed its durable restore. */
export function flushPendingDraftWrites(): void {
  void drainDraftWrites();
}

/**
 * Resolves once acpmux holds every draft typed so far, the last keystroke included: a page about to
 * let go (`pane.wakeState`, asked on every quit, an update's relaunch too) waits for it so the
 * process cannot end with a write still on its way. A write that fails keeps its text queued for the
 * next connection and resolves this at once.
 */
export function settlePendingDraftWrites(): Promise<void> {
  if (scheduledDraftWrites.size) flushScheduledDraftWrites();
  return pendingDraftWrites.size || flushingDraftWrites ? drainDraftWrites() : Promise.resolve();
}

/** The newest text this page queued for `sessionId`'s acpmux draft, or undefined when none is kept. */
export function lastQueuedDraftText(sessionId: string): string | undefined {
  const scheduled = scheduledDraftWrites.get(sessionId);
  if (scheduled) return scheduled.text || undefined;
  return lastQueuedDraft.get(sessionId);
}

/** A composer left `sessionId` (another chat, or the pane closed): its queued text is not compared again. */
/** A read found the prompt as acpmux holds it (`text`), with nothing of the page's on its way: that
 * is what a quit compares the editor with from here (lastQueuedDraftText), not an older write of the
 * page's. Before (cmux#28204 review at 9df3d754), a reconnect that took another pane's "B" kept the
 * page's older "A" there, so a quit wrote "B" over that pane's later "C". */
export function noteDraftHeld(sessionId: string, text: string): void {
  if (hasPendingDraftWrite(sessionId)) return;
  lastSyncedDraft.delete(sessionId);
  lastSyncedDraft.set(sessionId, text);
  if (lastSyncedDraft.size > MAX_CHAT_DRAFTS) {
    for (const candidate of lastSyncedDraft.keys()) {
      if (lastSyncedDraft.size <= MAX_CHAT_DRAFTS) break;
      if (candidate !== sessionId && !hasLiveDraftState(candidate)) lastSyncedDraft.delete(candidate);
    }
  }
  if (text) lastQueuedDraft.set(sessionId, text);
  else lastQueuedDraft.delete(sessionId);
}

export function forgetQueuedDraft(sessionId: string | undefined): void {
  if (!sessionId) return;
  lastQueuedDraft.delete(sessionId);
  lastSyncedDraft.delete(sessionId);
}

/** Returns whether a write this page made owns the session's newest value: one scheduled, queued, or
 * sent that acpmux has not answered yet. Any of them is newer than the draft a read returns meanwhile. */
export function hasPendingDraftWrite(sessionId: string | undefined): boolean {
  return Boolean(
    sessionId &&
    (scheduledDraftWrites.has(sessionId) || pendingDraftWrites.has(sessionId) || sentDraftWrites.has(sessionId)),
  );
}

/// Reads the last unsent prompt from the page's synchronous remount cache.
export function readPersistedDraft(sessionId: string | undefined): string | undefined {
  const key = persistedDraftKey(sessionId);
  if (!key) return undefined;
  try {
    return composerDraft(globalThis.localStorage?.getItem(key));
  } catch {
    // Private browsing and test hosts may not provide writable storage.
    return undefined;
  }
}

/// Stores text typed before the chat's acpmux draft was read in the remount cache only: a remount
/// (the composer swapped out while the chat loads or reconnects) brings it back, and the read
/// merges it with acpmux's draft before anything goes to acpmux.
export function cachePersistedDraft(sessionId: string | undefined, text: string): void {
  const key = persistedDraftKey(sessionId);
  if (!key) return;
  try {
    if (text.trim()) globalThis.localStorage?.setItem(key, text);
    else globalThis.localStorage?.removeItem(key);
  } catch {
    // A storage failure must never interrupt typing or sending.
  }
}

function cancelScheduledDraftWrite(sessionId: string): void {
  const scheduled = scheduledDraftWrites.get(sessionId);
  if (!scheduled) return;
  clearTimeout(scheduled.timer);
  scheduledDraftWrites.delete(sessionId);
}

/// Flushes debounced typed draft writes immediately (all sessions, or one `sessionId`).
export function flushScheduledDraftWrites(sessionId?: string): void {
  if (sessionId !== undefined) {
    const scheduled = scheduledDraftWrites.get(sessionId);
    if (!scheduled) return;
    cancelScheduledDraftWrite(sessionId);
    writePersistedDraft(scheduled.sessionId, scheduled.text);
    return;
  }
  const entries = [...scheduledDraftWrites.values()];
  for (const scheduled of entries) {
    cancelScheduledDraftWrite(scheduled.sessionId);
    writePersistedDraft(scheduled.sessionId, scheduled.text);
  }
}

/// Stores typed text in the local remount cache immediately and coalesces `_acpmux/draft_set`
/// writes over a trailing debounce with a max-wait ceiling so active typing does not flood the daemon.
export function scheduleTypedDraftWrite(
  sessionId: string | undefined,
  text: string,
  debounceMs = TYPED_DRAFT_DEBOUNCE_MS,
  maxWaitMs = TYPED_DRAFT_MAX_WAIT_MS,
): void {
  if (!sessionId?.trim()) return;
  cachePersistedDraft(sessionId, text);
  const existing = scheduledDraftWrites.get(sessionId);
  // If the user typed back to what acpmux already holds and nothing else is in flight, cancel any
  // scheduled write instead of sending a redundant `_acpmux/draft_set`.
  if (
    !pendingDraftWrites.has(sessionId) &&
    !sentDraftWrites.has(sessionId) &&
    lastSyncedDraft.has(sessionId) &&
    lastSyncedDraft.get(sessionId) === text
  ) {
    cancelScheduledDraftWrite(sessionId);
    if (text) lastQueuedDraft.set(sessionId, text);
    else lastQueuedDraft.delete(sessionId);
    return;
  }
  const now = Date.now();
  const firstAt = existing ? existing.firstAt : now;
  if (existing) clearTimeout(existing.timer);
  const remaining = Math.max(0, maxWaitMs - (now - firstAt));
  const wait = Math.min(debounceMs, remaining);
  if (wait <= 0) {
    scheduledDraftWrites.delete(sessionId);
    writePersistedDraft(sessionId, text);
    return;
  }
  if (text) lastQueuedDraft.set(sessionId, text);
  else lastQueuedDraft.delete(sessionId);
  const timer = setTimeout(() => {
    const entry = scheduledDraftWrites.get(sessionId);
    if (!entry) return;
    scheduledDraftWrites.delete(sessionId);
    writePersistedDraft(entry.sessionId, entry.text);
  }, wait);
  scheduledDraftWrites.set(sessionId, { sessionId, text, timer, firstAt });
}

/// Stores or clears an unsent prompt in the remount cache and daemon session state.
export function writePersistedDraft(sessionId: string | undefined, text: string): void {
  if (!sessionId?.trim()) return;
  cancelScheduledDraftWrite(sessionId);
  cachePersistedDraft(sessionId, text);
  const queued = pendingDraftWrites.get(sessionId);
  if (queued && queued.text === text) {
    flushPendingDraftWrites();
    return;
  }
  if (
    !queued &&
    !sentDraftWrites.has(sessionId) &&
    lastSyncedDraft.has(sessionId) &&
    lastSyncedDraft.get(sessionId) === text
  ) {
    if (text) lastQueuedDraft.set(sessionId, text);
    else lastQueuedDraft.delete(sessionId);
    return;
  }
  // Keep only the newest value per session. This preserves clear-after-type ordering when a
  // connection is down, without dropping the final clear or sending stale keystrokes on repair.
  pendingDraftWrites.set(sessionId, {
    sessionId,
    text,
    sequence: ++draftWriteSequence,
    generation: chatDrafts.get(sessionId)?.generation ?? 0,
  });
  lastSyncedDraft.delete(sessionId);
  lastSyncedDraft.set(sessionId, text);
  // A cleared draft is nothing to compare with: its entry goes, so the map holds only live drafts.
  if (text) lastQueuedDraft.set(sessionId, text);
  else lastQueuedDraft.delete(sessionId);
  flushPendingDraftWrites();
}

/// Reads the daemon draft; a missing page action is expected in browser-only and test hosts.
export async function readDurableDraft(sessionId: string | undefined): Promise<string | undefined> {
  return (await readDurableDraftState(sessionId))?.draft;
}

// Per chat, for the page's life (unmounts and remounts included, so a composer that comes back
// keeps it): whether this page read the chat's acpmux draft, and whether the person edited or sent
// from its prompt since the last settled read (`hydratedDraft`). One entry per chat the page opened.
// `generation` counts the edits and sends, so a write knows whether one came after it was queued.
// How many of the page's writes acpmux answered, by session (`readDurableDraftState`); one entry per
// chat the page wrote a draft for.
/** Most settled per-session draft metadata entries kept in LRU order; sessions with pending,
 *  queued, or in-flight writes are never evicted. */
export const MAX_CHAT_DRAFTS = 256;

const draftSettles = new Map<string, number>();
const chatDrafts = new Map<string, { read: boolean; edited: boolean; sent: boolean; generation: number }>();

function hasLiveDraftState(sessionId: string): boolean {
  return hasPendingDraftWrite(sessionId) || lastQueuedDraft.has(sessionId) || sentDraftWrites.has(sessionId);
}

function canEvictChatDraft(sessionId: string, entry: { read: boolean; edited: boolean; sent: boolean }): boolean {
  if (hasLiveDraftState(sessionId) || entry.edited || entry.sent) return false;
  // An unread chat with a localStorage remount copy may hold unsaved text typed before the first read.
  if (!entry.read && readPersistedDraft(sessionId)) return false;
  return true;
}

function pruneChatDrafts(keepSessionId?: string): void {
  if (chatDrafts.size > MAX_CHAT_DRAFTS) {
    for (const [candidate, entry] of chatDrafts) {
      if (chatDrafts.size <= MAX_CHAT_DRAFTS) break;
      if (candidate === keepSessionId || !canEvictChatDraft(candidate, entry)) continue;
      // Discard the stale remount copy when evicting a settled read history so returning after
      // another pane edited the draft cannot treat that old copy as first-read typed text.
      if (entry.read) cachePersistedDraft(candidate, "");
      chatDrafts.delete(candidate);
      draftSettles.delete(candidate);
      lastSyncedDraft.delete(candidate);
    }
  }
  if (draftSettles.size > MAX_CHAT_DRAFTS) {
    for (const candidate of draftSettles.keys()) {
      if (draftSettles.size <= MAX_CHAT_DRAFTS) break;
      if (candidate === keepSessionId || hasLiveDraftState(candidate) || chatDrafts.has(candidate)) continue;
      draftSettles.delete(candidate);
    }
  }
}

function chatDraft(sessionId: string) {
  let entry = chatDrafts.get(sessionId);
  if (entry) {
    chatDrafts.delete(sessionId);
    chatDrafts.set(sessionId, entry);
    return entry;
  }
  entry = { read: false, edited: false, sent: false, generation: 0 };
  chatDrafts.set(sessionId, entry);
  pruneChatDrafts(sessionId);
  return entry;
}

/** Current occupancy of the per-session draft metadata maps, for tests. */
export function composerDraftStats(): { chatDrafts: number; draftSettles: number } {
  return { chatDrafts: chatDrafts.size, draftSettles: draftSettles.size };
}

/** acpmux answered `write`: when nothing of the page's is still on its way for that chat and no
 * edit or send came after it was queued, acpmux holds the prompt as it is, so the edits and sends
 * before it are settled, as a read settles them (`markDraftRead`). Before (cmux#28204 review at
 * 470bd8b0), a read that came while the write was on its way left them set for good, so a later
 * read (another pane changed the draft meanwhile) kept this page's older text over the newer draft
 * and wrote it back. */
function settleDraftWrite(write: DraftWrite): void {
  const nextCount = (draftSettles.get(write.sessionId) ?? 0) + 1;
  draftSettles.delete(write.sessionId);
  draftSettles.set(write.sessionId, nextCount);
  pruneChatDrafts(write.sessionId);
  const entry = chatDrafts.get(write.sessionId);
  if (!entry || !entry.read || entry.generation !== write.generation) return;
  if (hasPendingDraftWrite(write.sessionId)) return;
  entry.edited = false;
  entry.sent = false;
}

/** What `hydratedDraft` needs to know of `sessionId` besides the texts. */
export function draftHistory(sessionId: string | undefined): {
  read: boolean;
  edited: boolean;
  sent: boolean;
  pendingWrite: boolean;
} {
  const entry = sessionId ? chatDrafts.get(sessionId) : undefined;
  return {
    read: entry?.read ?? false,
    edited: entry?.edited ?? false,
    sent: entry?.sent ?? false,
    pendingWrite: hasPendingDraftWrite(sessionId),
  };
}

/** Whether this page has read `sessionId`'s acpmux draft before. */
export function draftWasRead(sessionId: string | undefined): boolean {
  return Boolean(sessionId && chatDrafts.get(sessionId)?.read);
}

/** A read of `sessionId`'s draft answered and was applied. With nothing of the page's still on its
 * way to acpmux, the prompt and acpmux agree from here: earlier edits and sends are settled. */
export function markDraftRead(sessionId: string | undefined): void {
  if (!sessionId?.trim()) return;
  const entry = chatDraft(sessionId);
  entry.read = true;
  if (!hasPendingDraftWrite(sessionId)) {
    entry.edited = false;
    entry.sent = false;
  }
}

/** The person edited `sessionId`'s prompt (a clear included). */
export function noteDraftEdited(sessionId: string | undefined): void {
  if (!sessionId?.trim()) return;
  const entry = chatDraft(sessionId);
  entry.edited = true;
  entry.generation += 1;
}

/** The person sent from `sessionId`'s prompt: the text that was there is not a draft any more. */
export function noteDraftSent(sessionId: string | undefined): void {
  if (!sessionId?.trim()) return;
  const entry = chatDraft(sessionId);
  entry.sent = true;
  entry.generation += 1;
}

/// Reads the daemon draft: `{ draft }` once acpmux answered (`draft` undefined when it holds none),
/// or undefined when nothing could be read (no session, no page action yet, a failed or dropped
/// connection). "Unread" is never "no draft": a composer that took it for one would let what the
/// person typed while the chat loaded replace acpmux's saved draft.
///
/// A read is acpmux's draft when it was asked: a write of the page's answered while it was out
/// (`settleDraftWrite`, which settles the edits before it) makes it older than the prompt, and
/// applied it would put the old draft back over the acknowledged edit. Such a read is asked again,
/// a few times at most, then counts as unread (cmux#28204 review at 027ee470).
export async function readDurableDraftState(
  sessionId: string | undefined,
): Promise<{ draft: string | undefined } | undefined> {
  if (!sessionId?.trim()) return undefined;
  for (let attempt = 0; attempt < STALE_READ_RETRIES; attempt += 1) {
    const settled = draftSettles.get(sessionId) ?? 0;
    try {
      const action = pageDraftAction("chat.readDraft");
      if (!action) return undefined;
      const draft = daemonDraft(await action({ sessionId }));
      if ((draftSettles.get(sessionId) ?? 0) === settled) return { draft };
    } catch {
      return undefined;
    }
  }
  return undefined;
}

const STALE_READ_RETRIES = 4;

/**
 * How long a page about to let go waits for its composer's draft to land (`pane.wakeState`). The host's
 * ask waits longer (schemas/agent-pane/wake-state.json, which the host's test reads too).
 */
export const DRAFT_SETTLE_MS: number = wakeStateContract.draftSettleMs;

/** Waits for `composer`'s draft to reach the host (``ComposerHandle/settleDraft``), at most `ms`. */
export async function settleDraftWithin(
  composer: { settleDraft(): Promise<void> } | null | undefined,
  ms: number,
): Promise<void> {
  if (!composer) return;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const cap = new Promise<void>((resolve) => {
    timer = setTimeout(resolve, ms);
  });
  await Promise.race([composer.settleDraft().catch(() => undefined), cap]);
  clearTimeout(timer);
}
