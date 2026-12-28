import { useLayoutEffect, useState } from "react";
import type { AcpmuxSnapshot } from "./model";

type LocationState = Pick<AcpmuxSnapshot, "sessionId" | "summary" | "rows" | "queue" | "isWorking" | "canLoadOlder"> &
  Partial<Pick<AcpmuxSnapshot, "switching">>;

/// The chat has had its first send, by the session's own state: a turn acpmux recorded
/// (`turnCount`, counted when a prompt dispatches; older history to load counts as one), a user
/// prompt in the transcript that did not fail (the optimistic row of a prompt in flight included),
/// a turn running, or a prompt waiting in the queue (it runs where the chat is). A first send that
/// failed leaves only its failed row and no turn, so the chat is still new. An agent reply counts
/// too: the transcript tail a relaunch draws before the handshake can hold only replies, and no
/// summary yet, so without it the ring came in after the first frame (ask-66b7d014c3).
export function chatHasFirstSend(state: LocationState): boolean {
  const turns = state.summary?.turnCount ?? (state.canLoadOlder ? 1 : 0);
  return (
    turns > 0 ||
    state.isWorking ||
    state.queue.length > 0 ||
    state.rows.some((row) => (row.kind === "user" && !row.failed) || row.kind === "assistant")
  );
}

/// What the pane's host has said about the chat it shows: whether its handshake answered, whether
/// it named a new chat (`newSession`, a chat with no session yet), and whether document-start
/// context already proved this is a new chat (`injectedNewSession`) before handshake completes.
export type PaneChat = { handshaken: boolean; newSession: boolean; injectedNewSession?: boolean };

/// Whether the pane knows the chat it shows is one the location strip may be drawn for. A new
/// chat is known by document-start `injectedNewSession` or the handshake's `newSession`, a harness
/// switch's chat by `switching`, and any other chat by its session arriving in the snapshot
/// (`showsLocationRow` then reads its turns). Before that the pane may be an existing chat being
/// restored or opened, its agent service still starting: its snapshot is empty and looks like a
/// new chat's.
/// Leo (2026-10-30): "When I open up a existing tab I shouldn't see choose project
/// choose environment at the top of the composer".
export function paneKnowsNewChat(
  pane: PaneChat,
  state: Pick<AcpmuxSnapshot, "sessionId"> & Partial<Pick<AcpmuxSnapshot, "switching">>,
): boolean {
  if (pane.injectedNewSession) return true;
  if (!pane.handshaken) return false;
  return pane.newSession || Boolean(state.sessionId) || Boolean(state.switching);
}

/// Whether the composer shows its visible location strip (folder · computer · branch,
/// ComposerContext.tsx): only on a new chat, before its first send. Not every harness can change
/// folder or machine mid-chat, and cmux does not, so a started chat has no visible strip at all. A
/// selected session whose summary has not arrived (a reopened chat loading) is not known to be
/// new and shows none, so a chat with history never flashes it. `known` false (paneKnowsNewChat):
/// the host has not yet said which chat this is, so it shows none either.
export function showsLocationRow(state: LocationState, known = true): boolean {
  if (!known) return false;
  if (state.sessionId && state.summary?.sessionId !== state.sessionId && !state.switching) return false;
  if (state.sessionId && state.summary?.turnCount === undefined && !state.switching) return false;
  return !chatHasFirstSend(state);
}

/// The strip's kept slot (Composer.tsx): once a new chat has shown its strip, its 46px stays as an
/// unpainted slot through the first send, so the bottom-anchored controls do not move by it while the
/// first rows mount (cx-ncc.58). `session` is the chat the strip was seen for: a reopened or other
/// chat never inherits it. A queue takes the slot's place. A part of the bottom stack standing right
/// over the composer (`stackAbove`: the hat with its plan, subagents or commands, its pull tab, the
/// goal, a question) ends the slot for good: it stood as a 46px gap between that part and the card
/// (Lucas, 2026-11-12: "its completely detached"), and the part's arrival moves the rows anyway.
export type StripSlot = { session?: string };

///
/// `restored`: the relaunch copy drew this chat's composer with the slot (chatSnapshot/restoredDraft.ts
/// `restoredStripSlot`). The live composer takes it as if it had seen the strip itself, so it comes up
/// as tall as the copy and the swap moves nothing. Only the restored chat's copy says so: a chat
/// reopened from the list still never inherits a slot.
export function stripSlot(
  slot: StripSlot,
  now: { visible: boolean; session?: string; queued: boolean; stackAbove: boolean; restored?: boolean },
): { slot: StripSlot; keep: boolean } {
  if (now.visible && now.session !== undefined) return { slot: { session: now.session }, keep: false };
  if (now.restored && slot.session === undefined && now.session !== undefined) slot = { session: now.session };
  const held = !now.stackAbove && now.session !== undefined && slot.session === now.session;
  if (!held) return { slot: {}, keep: false };
  return { slot, keep: !now.visible && !now.queued };
}

class StripSlotHolder {
  value: StripSlot = {};

  commit(next: StripSlot): void {
    this.value = next;
  }
}

/// Commit-only hook around `stripSlot` so `Composer` computes whether to reserve the location strip
/// slot on Pass 1 without forcing a render-phase `setState` retry on chat switches or first send.
export function useStripSlot(now: {
  visible: boolean;
  session?: string;
  queued: boolean;
  stackAbove: boolean;
  readRestored?: () => boolean;
}): boolean {
  const [holder] = useState(() => new StripSlotHolder());
  // Clear a previous chat's held slot before checking `readRestored` so switching directly from
  // a held chat A to a restored chat B preserves B's restored 46px slot on Pass 1.
  const currentSlot = holder.value.session !== undefined && holder.value.session !== now.session ? {} : holder.value;
  const restored = currentSlot.session === undefined && !now.visible && now.readRestored ? now.readRestored() : false;
  const stripNow = stripSlot(currentSlot, {
    visible: now.visible,
    session: now.session,
    queued: now.queued,
    stackAbove: now.stackAbove,
    restored,
  });
  useLayoutEffect(() => {
    holder.commit(stripNow.slot);
  }, [holder, stripNow.slot]);
  return stripNow.keep;
}
