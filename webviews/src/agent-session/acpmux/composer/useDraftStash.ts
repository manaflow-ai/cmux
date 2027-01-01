// ⌃S in a composer (the chat's, the New Tab page's): the draft goes on its chat's stack in acpmux
// (draftStash.ts) and the prompt empties; on an empty prompt, or a pick from the Stashed chip, the
// newest (or the picked) one comes back, before whatever was typed meanwhile, so nothing typed is
// ever replaced. The composer gives its own draft's reads and writes.
import { useEffect, useLayoutEffect, useMemo, useRef } from "react";
import type { ComposerAttachment } from "../attachments";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { dropStashed, readStashed, stashDraft, useStash } from "./draftStash";

export type HeldDraft = { text: string; attachments: ComposerAttachment[] };

export type StashedComposer = {
  /// The draft as the prompt holds it now (no shell-run chips).
  held(): HeldDraft;
  /// Empties the prompt and its chips.
  clear(): void;
  /// Whether the prompt is not ready for a stash or a restore: an attachment still loading (its
  /// contents are not in the draft yet, and clearing would cancel it), or the chat's own draft
  /// still being read back over it. ⌃S and a pick wait, and the draft stays where it is.
  loading(): boolean;
  /// Puts a draft back in the prompt, before what is typed there.
  restore(text: string, attachments: ComposerAttachment[]): void;
  /// Gives the prompt the keys (the composer moves them through focusRoute, as the person asked).
  takeKeys(): void;
};

/// Whether `event` is ⌃S and nothing else.
export const isStashKey = (event: KeyboardEvent): boolean =>
  event.key === "s" && event.ctrlKey && !event.metaKey && !event.altKey && !event.shiftKey;

function hasEntryId(entries: readonly { id: string }[] | undefined, id: string): boolean {
  if (!entries) return false;
  for (let i = 0; i < entries.length; i += 1) {
    if (entries[i]!.id === id) return true;
  }
  return false;
}

function sameHeldDraft(now: HeldDraft, held: HeldDraft): boolean {
  if (now.text !== held.text || now.attachments.length !== held.attachments.length) return false;
  // The same chips, unchanged: one that changed since (an original's upload retried, adding its
  // path) is not what acpmux holds.
  for (let i = 0; i < now.attachments.length; i += 1) {
    if (now.attachments[i] !== held.attachments[i]) return false;
  }
  return true;
}

/// `leftovers`: another stack this composer lists after its own (a session's composer, the tab's
/// new-chat drafts that no move brought, Composer.tsx `stashMoves`). A pick takes a draft from the
/// stack it is on; ⌃S on an empty prompt brings the chat's own newest first.
export function useDraftStash(chat: string, composer: StashedComposer, leftovers?: string) {
  const own = useStash(chat);
  const others = useStash(leftovers ?? chat);
  const extra = leftovers && leftovers !== chat ? others : undefined;
  const stashed = useMemo(() => (extra?.length ? [...own, ...extra] : own), [own, extra]);
  const stackOf = (id: string) => (hasEntryId(extra, id) ? leftovers! : chat);
  const io = useRef(composer);
  // Whether the composer still shows `chat`: a stash's answer for a chat it left, or after it
  // closed, changes nothing here (the draft stays stashed, or stays where it was).
  const shownChat = useRef(chat);
  // Both from the committed render (a ref written in render could hold one React discards).
  useLayoutEffect(() => {
    io.current = composer;
    shownChat.current = chat;
  });
  const mounted = useRef(true);
  const cancelFrameRef = useRef<(() => void) | null>(null);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      cancelFrameRef.current?.();
      cancelFrameRef.current = null;
    };
  }, []);
  const showing = (on: string) => mounted.current && shownChat.current === on;
  // Still the draft `held` (a stash waits on acpmux's answer): what was typed since stays.
  const stillHeld = (held: HeldDraft) => sameHeldDraft(io.current.held(), held);
  // One stash or restore at a time, each to its end (a restore's drop included): a second ⌃S while
  // acpmux takes the draft would stash it twice, a second pick would put both back and drop both,
  // and a stash while a restore's drop is out could land first on a full stack and let an older
  // draft go before the drop frees its place.
  const busy = useRef(false);
  const stash = () => {
    if (busy.current) return;
    busy.current = true;
    const on = chat;
    const held = io.current.held();
    // The prompt empties once acpmux holds the draft; a refusal leaves it as it was.
    void stashDraft(on, held.text, held.attachments)
      .then((done) => done && showing(on) && stillHeld(held) && !io.current.loading() && io.current.clear())
      .finally(() => {
        busy.current = false;
      });
  };
  const unstash = (id?: string) => {
    const on = chat;
    const target = id ?? stashed[0]?.id;
    if (!target || busy.current || io.current.loading()) return;
    const from = stackOf(target);
    busy.current = true;
    void (async () => {
      // Read whole, put back before what the prompt holds, and dropped only once this composer has
      // it again in the same chat: until then acpmux keeps it, so a page that goes loses nothing.
      const entry = await readStashed(from, target);
      if (!entry || !showing(on) || io.current.loading()) return;
      io.current.restore(entry.text, entry.attachments);
      io.current.takeKeys();
      // Dropped once the composer has drawn it back, and only while it still shows the chat: one
      // closed or switched away first keeps the stashed copy.
      await new Promise<void>((resolve) => {
        let settled = false;
        let stopVisibility: (() => void) | undefined;
        let id = 0;
        const finish = () => {
          if (settled) return;
          settled = true;
          stopVisibility?.();
          stopVisibility = undefined;
          if (cancelFrameRef.current === cancel) cancelFrameRef.current = null;
          resolve();
        };
        const cancel = () => {
          if (id && typeof cancelAnimationFrame === "function") cancelAnimationFrame(id);
          id = 0;
          finish();
        };
        const doc = typeof document === "undefined" ? undefined : document;
        if (isPageHidden(doc) || typeof requestAnimationFrame !== "function") {
          queueMicrotask(finish);
          cancelFrameRef.current = cancel;
          return;
        }
        if (doc && typeof doc.addEventListener === "function") {
          stopVisibility = onPageVisibilityChange((hidden) => {
            if (hidden) cancel();
          }, doc);
        }
        id = requestAnimationFrame(finish);
        cancelFrameRef.current = cancel;
      });
      if (showing(on)) await dropStashed(from, entry.id);
    })().finally(() => {
      busy.current = false;
    });
  };
  /// ⌃S: a draft is stashed (one acpmux does not take stays in the prompt); an empty prompt
  /// brings the newest stashed one back. While an attachment loads it does neither.
  const toggle = () => {
    if (io.current.loading()) {
      io.current.takeKeys();
      return;
    }
    const held = io.current.held();
    if (held.text.trim() || held.attachments.length) stash();
    else unstash();
    io.current.takeKeys();
  };
  return { stashed, unstash, toggle };
}
