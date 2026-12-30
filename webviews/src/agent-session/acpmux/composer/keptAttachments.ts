import { useEffect, useLayoutEffect, useRef, useState } from "react";
import type { ComposerAttachment } from "../attachments";
import { appendAttachments } from "./attachmentIntakeModel";
import { holdWebSwap } from "../../../pages/shared/webSwap";
import { holdSwapReveal } from "../../../pages/shared/swapHandoff";
import { subscribePageVisibilityWake } from "../../../ui/pageVisibilityWake";
import { isPageHidden } from "../../../ui/visibleInterval";
import { sameJson } from "../sameJson";

/// Where the host keeps each chat's unsent chips (AgentPaneDraftAttachments.swift), so reopening
/// the chat, restoring it from the archive or relaunching after a crash brings them back with the
/// draft's text (Leo 2026-10-20). A chip's contents travel once: a later write names it without
/// them and the host keeps the file it has. `write` answers the ids of the chips whose contents the
/// host holds (`{held}`); a chip it does not hold goes with its contents next time.
export type KeptAttachments = {
  read(sessionId: string): Promise<ComposerAttachment[]>;
  write(sessionId: string, attachments: ComposerAttachment[]): Promise<{ held?: unknown } | null | undefined>;
  /// Optional recovery signal (e.g., `onDraftActionsChanged` on reconnect) to retry failed reads
  /// and deferred mid-read handoffs without timer polling.
  onReconnect?: (listener: () => void) => () => void;
};

/// How long the chips rest before they go to the host, so several picks or a paste of four
/// screenshots write once.
export const KEPT_ATTACHMENTS_SETTLE_MS = 300;

/// The chips a chat keeps: a shell run's chip stays with its page (its output fills when the prompt goes).
/// A video's poster, frames and transcript stay too: the host reads them again when the chip comes
/// back (composer/videoAttachments.ts), so a draft write never carries them.
export function keptChips(attachments: readonly ComposerAttachment[]): ComposerAttachment[] {
  const keptList: ComposerAttachment[] = [];
  for (let i = 0; i < attachments.length; i += 1) {
    const chip = attachments[i]!;
    if (chip.shellRun) continue;
    if (!chip.video && !chip.transcript) {
      keptList.push(chip);
      continue;
    }
    const { video: _video, transcript: _transcript, ...kept } = chip;
    keptList.push(kept);
  }
  return keptList;
}

/// Each store's per-chat handoffs still going (`keepElsewhere` and mid-read leaves), so the next
/// waits for them without ever blocking a different store instance.
const handoffsByStore = new WeakMap<KeptAttachments, Map<string, Promise<void>>>();

function storeHandoffs(store: KeptAttachments): Map<string, Promise<void>> {
  let map = handoffsByStore.get(store);
  if (!map) {
    map = new Map();
    handoffsByStore.set(store, map);
  }
  return map;
}

/// Adds `chips` to chat `chat`'s kept chips: a file whose read ended after the composer left that
/// chat (attachmentIntake.ts `elsewhere`). A batch's chips are ready at their own times, so one
/// chat's handoffs go one after another: each reads what the last wrote, never over it.
export function keepElsewhere(store: KeptAttachments, chat: string, chips: ComposerAttachment[]): Promise<void> {
  const handoffs = storeHandoffs(store);
  const next = (handoffs.get(chat) ?? Promise.resolve())
    .then(() => store.read(chat))
    .catch(() => [])
    .then((kept) => store.write(chat, appendAttachments(kept, chips)))
    .then(
      () => undefined,
      () => undefined,
    );
  handoffs.set(chat, next);
  void next.then(() => {
    if (handoffs.get(chat) === next) handoffs.delete(chat);
  });
  return next;
}

type Pending = { sessionId: string; chips: ComposerAttachment[]; timer: ReturnType<typeof setTimeout> };

/// Puts chat `sessionId`'s kept chips back when it shows and keeps them as they change. `carrying`
/// says, when the session changes, whether the chips held now move to the new one (a harness
/// switch's new session, as the typed prompt does); otherwise the chat shows only its own. Nothing
/// is written for a chat before its read, so a page that opens empty never erases what it gets back.
export function useKeptAttachments(
  sessionId: string | undefined,
  attachments: ComposerAttachment[],
  setAttachments: (update: (current: ComposerAttachment[]) => ComposerAttachment[]) => void,
  store: KeptAttachments | undefined,
  carrying: () => boolean,
  suppressCarry: (from: string | undefined) => boolean = () => false,
): boolean {
  const [readFor, setReadFor] = useState<string>();
  const [readRetry, setReadRetry] = useState(0);
  const awaitingRetry = useRef(false);
  /// The chips' ids the host holds for the chat as last written, and which of them it has contents for.
  const written = useRef<{
    sessionId?: string;
    chips?: readonly ComposerAttachment[];
    refused?: boolean;
    stored: Set<string>;
  }>({
    stored: new Set(),
  });
  const pending = useRef<Pending | undefined>(undefined);
  /// The newest write: only its answer says what the host holds.
  const sequence = useRef(0);
  const carry = useRef(carrying);
  const suppressCarryRef = useRef(suppressCarry);
  /// The chat whose chips are currently shown (undefined when sessionless / New Chat) and its store,
  /// so leaving a chat saves any unsaved chips and clears visible state synchronously unless carried.
  const ownerSession = useRef<string | undefined>(undefined);
  const ownerStore = useRef<KeptAttachments | undefined>(store);
  /// Writes sent and not answered yet.
  const inFlight = useRef(0);
  /// Each chat's newest write, and the chats whose newest write the host refused (with what it held).
  const lastWrite = useRef(new Map<string, number>());
  const refused = useRef(new Map<string, ComposerAttachment[]>());
  /// Chips added to a chat left before its read finished, kept here when the handoff read or write
  /// failed so we never overwrite that chat's saved list before a read succeeds.
  const pendingHandoffs = useRef(new Map<string, ComposerAttachment[]>());
  /// Chip ids shown for the current chat after a deferred-handoff read failure, and ids the user
  /// removed before a retry read succeeded so retries never put removed chips back.
  const trackingUnreadRemovals = useRef(false);
  const unreadShown = useRef(new Set<string>());
  const removedWhileUnread = useRef(new Set<string>());
  /// What a web update's reload would bring back (pages/shared/webSwap.ts).
  const shown = useRef({ sessionId, attachments, readFor, store });

  /// Writes chat `sessionId`'s chips: the shown chat's (`shownChat`) also says what the host holds now.
  const write = (sessionId: string, chips: ComposerAttachment[], sent: ComposerAttachment[], shownChat: boolean) => {
    if (!store) return;
    const n = ++sequence.current;
    lastWrite.current.set(sessionId, n);
    inFlight.current += 1;
    const settle = (held: Set<string>, failed = false) => {
      inFlight.current -= 1;
      // Only the chat's newest write says what the host keeps for it.
      if (lastWrite.current.get(sessionId) !== n) return;
      // A refused write goes again on the next ask, even once another chat shows.
      if (failed) refused.current.set(sessionId, chips);
      else refused.current.delete(sessionId);
      if (!shownChat || written.current.sessionId !== sessionId) return;
      written.current.stored = held;
      // A refused write holds nothing: the same chips coming back go again.
      if (failed) {
        written.current.chips = undefined;
        written.current.refused = true;
      }
    };
    void store.write(sessionId, sent).then(
      (reply) => {
        const held = new Set<string>();
        if (Array.isArray(reply?.held)) {
          for (let i = 0; i < reply.held.length; i += 1) {
            const id = reply.held[i];
            if (typeof id === "string") held.add(id);
          }
        }
        settle(held);
      },
      () => settle(new Set(), true),
    );
  };
  const send = (sessionId: string, chips: ComposerAttachment[]) => {
    if (!store) return;
    // Only chips still here keep their "already sent": one sent, then put back, goes again in full.
    const had = written.current.sessionId === sessionId ? written.current.stored : undefined;
    const stored = new Set<string>();
    const sent: ComposerAttachment[] = new Array(chips.length);
    for (let i = 0; i < chips.length; i += 1) {
      const chip = chips[i]!;
      const alreadyStored = had !== undefined && had.has(chip.id);
      if (alreadyStored) stored.add(chip.id);
      sent[i] = chip.data && alreadyStored ? { ...chip, data: undefined } : chip;
    }
    written.current = { sessionId, chips, stored };
    write(sessionId, chips, sent, true);
  };
  const writeNow = useRef(write);
  const flush = () => {
    const next = pending.current;
    if (!next) return;
    clearTimeout(next.timer);
    pending.current = undefined;
    send(next.sessionId, next.chips);
  };
  const flushNow = useRef(flush);
  const sendNow = useRef(send);
  /// Merges `chips` into `chat`'s saved draft only after reading `chat` succeeds; if either the
  /// read or write fails, keeps `chips` in `pendingHandoffs` without overwriting saved attachments.
  const handoffUnsaved = (targetStore: KeptAttachments, chat: string, chips: ComposerAttachment[]) => {
    if (!chips.length) return;
    const handoffs = storeHandoffs(targetStore);
    const writtenIds = new Set<string>();
    for (let i = 0; i < chips.length; i += 1) writtenIds.add(chips[i]!.id);
    inFlight.current += 1;
    const next = (handoffs.get(chat) ?? Promise.resolve())
      .then(() => targetStore.read(chat))
      .then((kept) => {
        const existing = Array.isArray(kept) ? kept : [];
        return targetStore.write(chat, appendAttachments(existing, chips));
      })
      .then(
        () => {
          const remaining = pendingHandoffs.current.get(chat)?.filter((chip) => !writtenIds.has(chip.id));
          if (remaining?.length) pendingHandoffs.current.set(chat, remaining);
          else pendingHandoffs.current.delete(chat);
        },
        () => {
          pendingHandoffs.current.set(chat, appendAttachments(pendingHandoffs.current.get(chat) ?? [], chips));
        },
      )
      .finally(() => {
        inFlight.current -= 1;
      });
    handoffs.set(chat, next);
    void next.then(() => {
      if (handoffs.get(chat) === next) handoffs.delete(chat);
    });
  };
  const handoffNow = useRef(handoffUnsaved);
  useLayoutEffect(() => {
    carry.current = carrying;
    suppressCarryRef.current = suppressCarry;
    shown.current = { sessionId, attachments, readFor, store };
    writeNow.current = write;
    flushNow.current = flush;
    sendNow.current = send;
    handoffNow.current = handoffUnsaved;
  });
  const retryReadNow = useRef(() => setReadRetry((n) => n + 1));

  useEffect(() => {
    const prevOwner = ownerSession.current;
    const prevStore = ownerStore.current;
    const nextSession = sessionId || undefined;
    // The last chat's chips reach the host before this chat's are read or left.
    flush();
    const keepHeld = carry.current();
    const suppressed = suppressCarryRef.current(prevOwner);
    // Leaving a chat clears its staged chips unless carried over; leaving a sessionless/New Chat
    // composer preserves staged chips for the session being created (matching Composer text
    // promotion) unless carry from `undefined` is explicitly suppressed (text-only recovery).
    if (prevOwner !== nextSession) {
      trackingUnreadRemovals.current = false;
      unreadShown.current.clear();
      removedWhileUnread.current.clear();
    }
    const switchingAway = prevOwner !== nextSession && (prevOwner !== undefined ? !keepHeld || suppressed : suppressed);
    if (switchingAway) {
      if (prevOwner !== undefined && prevStore) {
        const unsaved = keptChips(shown.current.attachments);
        const alreadySaved =
          written.current.sessionId === prevOwner && sameChipSignature(written.current.chips, unsaved);
        if (!alreadySaved) {
          if (shown.current.readFor !== prevOwner) {
            // Leaving before the prior chat's read finished: the write effect never scheduled a save,
            // so merge any chips added meanwhile into that chat's store before clearing visible state.
            if (unsaved.length) handoffUnsaved(prevStore, prevOwner, unsaved);
          } else if (written.current.sessionId === prevOwner) {
            send(prevOwner, unsaved);
          }
        }
      }
      // Clear the prior chat's chips synchronously so they never render or send in the next chat
      // (while its async read is in flight) or in New Chat (`nextSession === undefined`).
      setAttachments((held) => (held.length ? [] : held));
      ownerSession.current = nextSession;
      ownerStore.current = store;
    } else if (nextSession !== undefined) {
      ownerSession.current = nextSession;
      ownerStore.current = store;
    } else if (!keepHeld) {
      ownerStore.current = store;
    }
    // Not read until this read answers: a chat shown again reads its chips again.
    awaitingRetry.current = false;
    setReadFor(undefined);
    if (!nextSession || !store) return;
    let current = true;
    // Wait for any in-flight handoff for this chat before reading it back.
    const handoff = storeHandoffs(store).get(nextSession);
    let readFailed = false;
    void (handoff ? handoff.then(() => store.read(nextSession)) : store.read(nextSession))
      .catch(() => {
        readFailed = true;
        return [];
      })
      .then((kept) => {
        if (!current) return;
        const read = Array.isArray(kept) ? kept : [];
        const stored = new Set<string>();
        for (let i = 0; i < read.length; i += 1) stored.add(read[i]!.id);
        written.current = { sessionId: nextSession, chips: read, stored };
        // This chat's last write was refused or a prior mid-read handoff failed: merge those chips
        // back with the read result so they are never lost, excluding any chips the user already
        // removed while the chat was unread. If this read also failed while a handoff or unread
        // removal is pending, keep the chips visible without marking the chat read so we never
        // overwrite saved attachments until a reconnect retry succeeds.
        const removed = removedWhileUnread.current;
        const unkept = refused.current.get(nextSession);
        const deferred = pendingHandoffs.current.get(nextSession);
        let back = read;
        let backIds: ReadonlySet<string> = stored;
        if (unkept || deferred) {
          const mergedIds = new Set(stored);
          const merged = read.slice();
          if (unkept) {
            for (let i = 0; i < unkept.length; i += 1) {
              const chip = unkept[i]!;
              if (!mergedIds.has(chip.id)) {
                mergedIds.add(chip.id);
                merged.push(chip);
              }
            }
          }
          if (deferred) {
            for (let i = 0; i < deferred.length; i += 1) {
              const chip = deferred[i]!;
              if (!mergedIds.has(chip.id)) {
                mergedIds.add(chip.id);
                merged.push(chip);
              }
            }
            if (!readFailed) pendingHandoffs.current.delete(nextSession);
          }
          back = merged;
          backIds = mergedIds;
        }
        if (removed.size) {
          const filtered: ComposerAttachment[] = [];
          const filteredIds = new Set<string>();
          for (let i = 0; i < back.length; i += 1) {
            const chip = back[i]!;
            if (!removed.has(chip.id)) {
              filtered.push(chip);
              filteredIds.add(chip.id);
            }
          }
          back = filtered;
          backIds = filteredIds;
        }
        if (unkept || deferred || removed.size) {
          written.current.chips = undefined;
          written.current.refused = true;
        }
        // Any chips still held belong to this chat: either carried intentionally, promoted from
        // `undefined -> firstSession`, or pasted/dropped into this chat while `store.read` was in flight.
        setAttachments((held) => {
          if (!back.length) return held;
          const merged = back.slice();
          for (let i = 0; i < held.length; i += 1) {
            const chip = held[i]!;
            if (!backIds.has(chip.id)) merged.push(chip);
          }
          return merged;
        });
        if (readFailed && (deferred || removed.size > 0)) {
          trackingUnreadRemovals.current = true;
          awaitingRetry.current = true;
        } else {
          trackingUnreadRemovals.current = false;
          unreadShown.current.clear();
          removedWhileUnread.current.clear();
          setReadFor(nextSession);
        }
      });
    return () => {
      current = false;
      awaitingRetry.current = false;
    };
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- flush only sends what rests; a chat is read once per session (and retried on reconnect after deferred-handoff read failure).
  }, [sessionId, store, setAttachments, readRetry]);

  // Retry failed reads and deferred mid-read handoffs when the store signals a reconnect (no polling).
  useEffect(() => {
    if (!store?.onReconnect) return;
    return store.onReconnect(() => {
      const active = shown.current.sessionId;
      for (const [chat, chips] of pendingHandoffs.current) {
        if (chat === active) continue;
        pendingHandoffs.current.delete(chat);
        handoffNow.current(store, chat, chips);
      }
      if (awaitingRetry.current) {
        awaitingRetry.current = false;
        retryReadNow.current();
      }
    });
  }, [store]);

  useEffect(() => {
    if (!sessionId || !store) return;
    if (readFor !== sessionId) {
      if (!trackingUnreadRemovals.current) return;
      // Track chips shown after a deferred-handoff read failure so a user removal before a retry
      // succeeds prunes the deferred copy and prevents retries from re-inserting it.
      const currentIds = new Set<string>();
      for (let i = 0; i < attachments.length; i += 1) currentIds.add(attachments[i]!.id);
      for (const id of unreadShown.current) {
        if (!currentIds.has(id)) {
          removedWhileUnread.current.add(id);
          unreadShown.current.delete(id);
        }
      }
      for (const id of currentIds) {
        removedWhileUnread.current.delete(id);
        unreadShown.current.add(id);
      }
      const deferred = pendingHandoffs.current.get(sessionId);
      if (deferred && removedWhileUnread.current.size) {
        const remaining = deferred.filter((chip) => !removedWhileUnread.current.has(chip.id));
        if (remaining.length) pendingHandoffs.current.set(sessionId, remaining);
        else pendingHandoffs.current.delete(sessionId);
      }
      return;
    }
    const chips = keptChips(attachments);
    // Back to what the host has (a chip pasted and sent or removed before it rested): a write still
    // resting would put back what is gone, so it is dropped.
    if (written.current.sessionId === sessionId && sameChipSignature(written.current.chips, chips)) {
      if (pending.current) clearTimeout(pending.current.timer);
      pending.current = undefined;
      return;
    }
    if (pending.current?.sessionId === sessionId && sameChipSignature(pending.current.chips, chips)) return;
    if (pending.current) clearTimeout(pending.current.timer);
    pending.current = {
      sessionId,
      chips,
      timer: setTimeout(() => {
        pending.current = undefined;
        send(sessionId, chips);
      }, KEPT_ATTACHMENTS_SETTLE_MS),
    };
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- send is this render's; the timer sends what this render held.
  }, [sessionId, store, readFor, attachments]);

  // WEB-SWAP: a web update reloads the page only once the host holds every chip as shown, with
  // its contents: a chip still resting, in flight, refused or not read back yet waits for it.
  useEffect(
    () =>
      holdWebSwap(() => {
        const { sessionId, attachments, readFor, store } = shown.current;
        if (attachments.some((chip) => chip.shellRun)) return "composer.shell-run";
        // A write resting or in flight (a removal's empty list too): what a reload reads back is not known yet.
        if (pending.current || inFlight.current) return "composer.attachments-unsaved";
        // Another chat's refused write or deferred mid-read handoff: retry once per ask.
        let other = false;
        for (const [chat, chips] of refused.current) {
          if (chat === sessionId) continue;
          writeNow.current(chat, chips, chips, false);
          other = true;
        }
        for (const [chat, chips] of pendingHandoffs.current) {
          if (chat === sessionId) continue;
          if (store) {
            pendingHandoffs.current.delete(chat);
            handoffNow.current(store, chat, chips);
          }
          other = true;
        }
        if (other) return "composer.attachments-unsaved";
        const chips = keptChips(attachments);
        // The host's chips not read back yet: a page that reloads now reads them then.
        if (sessionId && store && readFor !== sessionId) {
          if (awaitingRetry.current) {
            awaitingRetry.current = false;
            retryReadNow.current();
          }
          return "composer.attachments-unread";
        }
        if (!sessionId || !store) return chips.length ? "composer.attachments-unkept" : null;
        const kept = written.current;
        const behind =
          kept.sessionId !== sessionId ||
          !sameChipSignature(kept.chips, chips) ||
          chips.some((chip) => chip.data && !kept.stored.has(chip.id));
        if (!behind) return null;
        // The host refused the last write: it goes again now, once per ask, so a passing refusal
        // does not hold the update for good. (A host that keeps fewer bytes than shown holds it.)
        if (kept.refused) sendNow.current(sessionId, chips);
        return "composer.attachments-unsaved";
      }),
    [],
  );

  // GRACEFUL-SWAP: a swapped-in page stays under the host's still until the chat's kept chips are
  // read back: the host's read can answer after the DOM went quiet, and a chip row arriving then
  // pushed the composer up after the page showed (Leo 2026-11-22: "no shift, no anything").
  useEffect(
    () =>
      holdSwapReveal(() => {
        const { sessionId, readFor, store } = shown.current;
        return sessionId && store && readFor !== sessionId ? "composer.chips-unread" : null;
      }),
    [],
  );

  // A page closing or going away (its tab closed, the chat archived) with a write still resting
  // sends it now: the web page may be gone before React unmounts anything.
  useEffect(() => {
    const away = () => flushNow.current();
    window.addEventListener("pagehide", away);
    const stopVisibility = subscribePageVisibilityWake(() => isPageHidden(document) && flushNow.current());
    return () => {
      window.removeEventListener("pagehide", away);
      stopVisibility();
      flushNow.current();
    };
  }, []);
  // Whether the chat's own chips were read: until then a read still out sets them over what the
  // prompt holds (a stash restored meanwhile would lose its chips).
  return !sessionId || !store || readFor === sessionId;
}

/// What a write would change: each chip's id; its source, which the host may say a moment after
/// the chip appears (composer/attachmentSources.ts); and its paths, since a file's full-resolution
/// original may finish uploading after the preview chip was already saved (SW-00). Only short
/// metadata: image data and long pasted text still travel once, never on every render.
function sameChipSignature(a: readonly ComposerAttachment[] | undefined, b: readonly ComposerAttachment[]): boolean {
  if (!a || a.length !== b.length) return false;
  if (a === b) return true;
  for (let i = 0; i < a.length; i += 1) {
    const left = a[i];
    const right = b[i];
    if (left === right) continue;
    if (
      left.id !== right.id ||
      left.path !== right.path ||
      left.originalPath !== right.originalPath ||
      left.originalName !== right.originalName ||
      !sameJson(left.source ?? null, right.source ?? null)
    ) {
      return false;
    }
  }
  return true;
}
