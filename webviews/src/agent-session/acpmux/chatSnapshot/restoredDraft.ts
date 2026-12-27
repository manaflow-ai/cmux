// The prompt a restored chat's composer showed when its page last wrote its copy (``ChatSnapshot/draft``,
// kept by the host with the copy or with the reason it wrote none), for the live composer's first
// frame. After a relaunch the copy draws the composer with its draft in it, and acpmux's own draft
// read answers only once the page's connection is up (13 s on Leo's 2026-11-22 relaunch). The
// composer opened empty meanwhile, so the swap dropped the box to one line and the read grew it back
// (Leo, 2026-11-22: "composer dips down then goes back up"). The composer holds this text from its
// first frame instead, as acpmux's draft last seen, until that read answers (Composer.tsx
// `applyDraftRead`): untouched, the read's draft replaces it; typed on, what was typed stays.

import { SNAPSHOT_HOST_TAG } from "./shared";

/// The global the host's `__snapshot/chat.js` sets to the restored tab's chat (AgentPaneChatSnapshots.swift).
const RESTORED_CHAT = "__cmuxRestoredChat";
/// The global that script sets to the prompt the chat's composer showed, only when there was one
/// (AgentPaneChatSnapshots.swift `draftGlobal`).
const RESTORED_DRAFT = "__cmuxRestoredDraft";
/// The event that script sends once it set its globals; it loads `async`, so it can come after the
/// composer mounted.
export const RESTORED_CHAT_EVENT = "cmux-restored-chat";

/// Most of a draft a copy carries beside its markup, in UTF-16 units: a pasted log is left out
/// (the composer then opens as before), so the copy stays inside the host's bound.
export const SNAPSHOT_DRAFT_MAX_CHARS = 64 * 1024;

/// Maximum per-session entries retained in `replaced` and `copySlots` (LRU) for bounded RAM.
export const MAX_RESTORED_DRAFT_ENTRIES = 256;

/// Chats whose stood-in prompt an acpmux read replaced: never drawn again on this page.
const replaced = new Set<string>();

function markSetBounded(set: Set<string>, key: string): void {
  set.delete(key);
  set.add(key);
  while (set.size > MAX_RESTORED_DRAFT_ENTRIES) {
    const oldest = set.values().next().value;
    if (oldest === undefined) break;
    set.delete(oldest);
  }
}

/// The prompt the host served for chat `sessionId`, or undefined: none served, another chat's, an
/// empty prompt, or one an acpmux read of this page already answered for.
export function restoredDraft(sessionId: string | undefined): string | undefined {
  if (!sessionId || typeof window === "undefined") return undefined;
  if (replaced.has(sessionId)) {
    replaced.delete(sessionId);
    replaced.add(sessionId);
    return undefined;
  }
  const globals = window as unknown as Record<string, unknown>;
  if (globals[RESTORED_CHAT] !== sessionId) return undefined;
  const draft = globals[RESTORED_DRAFT];
  return typeof draft === "string" && draft.trim() ? draft : undefined;
}

/// An acpmux read of `sessionId`'s draft answered: from here the prompt is acpmux's, and a composer
/// that mounts again on this page never draws the copy's.
export function replacedRestoredDraft(sessionId: string | undefined): void {
  if (sessionId) markSetBounded(replaced, sessionId);
}

/// The draft the copy (or miss) being written carries: the composer's text, or none when it is
/// empty or larger than ``SNAPSHOT_DRAFT_MAX_CHARS``.
export function snapshotDraft(text: string | undefined): string | undefined {
  return text?.trim() && text.length <= SNAPSHOT_DRAFT_MAX_CHARS ? text : undefined;
}

/// The new chat strip's kept slot (locationRow.ts `stripSlot`) as the relaunch copy drew it: whether
/// the restored chat `sessionId`'s composer held the 46px slot when its page wrote the copy. The slot
/// lived only in the composer's state, so the copy drew the composer 134px tall and the live one
/// came up 88px; the swap waited its 600ms for them to match, then went, and every row moved 46px
/// down (relaunch-shift frames, swap_diff `composer` 134 -> 88; Leo, 2026-11-11, on how the loading
/// looked after restarting). Read once per chat while the copy is in the document, then kept, so a
/// composer that mounts after the swap reads the same answer.
const copySlots = new Map<string, boolean>();
const COPY_SLOT = ".acpmux-composer > .acpmux-composer-strip-placeholder";

export function restoredStripSlot(sessionId: string | undefined, doc?: Document): boolean {
  if (!sessionId || typeof window === "undefined") return false;
  const known = copySlots.get(sessionId);
  if (known !== undefined) {
    copySlots.delete(sessionId);
    copySlots.set(sessionId, known);
    return known;
  }
  if ((window as unknown as Record<string, unknown>)[RESTORED_CHAT] !== sessionId) return false;
  const copy = (doc ?? document).querySelector(SNAPSHOT_HOST_TAG)?.shadowRoot;
  if (!copy) return false;
  const held = copy.querySelector(COPY_SLOT) !== null;
  copySlots.delete(sessionId);
  copySlots.set(sessionId, held);
  while (copySlots.size > MAX_RESTORED_DRAFT_ENTRIES) {
    const oldest = copySlots.keys().next().value;
    if (oldest === undefined) break;
    copySlots.delete(oldest);
  }
  return held;
}

/// Tests: a new page.
export function resetRestoredDraftsForTests(): void {
  replaced.clear();
  copySlots.clear();
}

/// Tests only: current bounded cache sizes.
export const restoredDraftCacheSizesForTests = (): { replaced: number; copySlots: number } => ({
  replaced: replaced.size,
  copySlots: copySlots.size,
});
