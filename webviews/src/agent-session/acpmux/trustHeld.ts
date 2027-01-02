// Prompts sent while the folder's trust question is open (Leo 2026-10-21, P0: a pending trust
// prompt never blocks sending, steering or answering a question). Send stays on: while
// useFolderTrustAsk holds prompts (`blocked`: question open, folder untrusted, or trust still being
// read), every prompt waits in the composer's queue under "Waiting for folder trust"
// (ComposerQueue.tsx). They go in order, each once acpmux took the previous, when the folder is
// trusted. Not now keeps them to edit or remove; none is dropped. None goes before the answer:
// acpmux would refuse it (`trust_gate.rs`). A steer waits the same way and goes as an ordinary
// prompt. A trust read in flight holds nothing (#28088): a prompt sent then goes, and one acpmux
// refuses for trust joins the hold (App.tsx `holdRefused`).
//
// Each keeps its own send's gesture (heldPrompt.ts): the Trust click's gesture goes to the trust
// answer, and the host keeps one ticket per held prompt (AgentPaneGestureIntent.slot,
// `session/prompt#<promptId>`) for AgentPaneUserGestures.heldPromptLifetime. A ticket is spent
// when its prompt goes, so a prompt acpmux refuses again returns to the composer for a new
// gesture; one kept in the chat as a failed row (App.tsx `keptInChat`) stays there.
//
// Prompts live with the page: a hidden page holding or sending any is not let go
// (`pane.wakeState` `holdsPrompts`, AgentPageHibernation.swift); quitting puts them back into
// drafts (`release`).
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import type { ComposerAttachment } from "./attachments";
import type { SendGesture } from "./heldPrompt";
import { attachedImages, queuedInlineParts } from "./direct";
import { inlinePlainText, inlinePrompt } from "./inlinePrompt";
import type { QueueEdit, QueuedPrompt } from "./model";
import type { StartingSend } from "./startingSends";

export type TrustHeldPrompt = {
  /// Its prompt id, kept when it goes (its gesture ticket names it).
  id: string;
  /// The chat it was sent in, undefined for a new chat before its start, and that chat's folder.
  chat: string | undefined;
  cwd: string | undefined;
  text: string;
  attachments: ComposerAttachment[];
  /// The gesture ticket its send reserves for its prompt id (`transport.gesture`); none if the host
  /// gave none. It goes once this settles.
  ticket: Promise<string | undefined>;
  /// Held while the chat's Cloud machine wakes (cloudWake.ts), not for trust: reserves no ticket (it
  /// would end with the connection the wake replaces) and goes with the send's gesture once the chat is back.
  waking?: true;
  /// When it was sent (Date.now()): a waking prompt's transcript row shows it (startingSends.ts).
  at?: number;
};

/// Whether `entry` was sent in the chat shown: its session, or for a new chat its folder, so a new
/// chat's prompts never go to another new chat picked meanwhile.
export function sentIn(entry: TrustHeldPrompt, chat: string | undefined, cwd: string | undefined): boolean {
  return entry.chat === chat && (chat !== undefined || entry.cwd === cwd);
}

/// Where prompts the hold gives back go (refusal or quitting page), each list in order: the shown
/// chat's into its composer; another chat's into its draft (the shown chat's when no composer shows,
/// e.g. a hand-off review); a new chat's into the composer while the tab's new chat shows, else into
/// what the tab's new chat gets next (`later`), never another chat's composer.
export function whereHeldGoes(
  entries: readonly TrustHeldPrompt[],
  shownChat: string | undefined,
  composerShows: boolean,
): { composer: TrustHeldPrompt[]; drafts: Map<string, TrustHeldPrompt[]>; later: TrustHeldPrompt[] } {
  const composer: TrustHeldPrompt[] = [];
  const drafts = new Map<string, TrustHeldPrompt[]>();
  const later: TrustHeldPrompt[] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    if (entry.chat !== undefined && (entry.chat !== shownChat || !composerShows)) {
      const list = drafts.get(entry.chat);
      if (list) list.push(entry);
      else drafts.set(entry.chat, [entry]);
    } else if (composerShows && entry.chat === shownChat) composer.push(entry);
    else later.push(entry);
  }
  return { composer, drafts, later };
}

/// A held prompt's send found another chat shown once its ticket came: it did not go.
/// `session`: the session a new chat's start made, which it and its backlog now belong to.
export function movedOn(session?: string): Error {
  // l10n-allow: never shown; the hold reads only `moved` and `session`.
  return Object.assign(new Error("the chat shown changed"), { moved: true, ...(session ? { session } : {}) });
}

/// The held prompts of the chat shown (`chat`, and `cwd` for a new chat) as composer queue rows.
export function heldQueueRows(
  held: readonly TrustHeldPrompt[],
  chat: string | undefined,
  cwd: string | undefined,
): QueuedPrompt[] {
  return held
    .filter((entry) => sentIn(entry, chat, cwd))
    .map((entry) => {
      const images = attachedImages(entry.attachments);
      const inlineParts = queuedInlineParts(entry.attachments, inlinePrompt(entry.text, entry.attachments)?.parts);
      return {
        id: entry.id,
        prompt: inlinePlainText(entry.text, entry.attachments),
        held: true,
        ...(entry.waking ? { waking: true as const } : {}),
        ...(images.length ? { images } : {}),
        ...(inlineParts?.length ? { inlineParts } : {}),
      };
    });
}

/// The held prompts of the chat shown waiting for its Cloud machine, as transcript rows
/// (startingSends.ts `withWakingPrompts`).
export function wakingStartingSends(
  held: readonly TrustHeldPrompt[],
  chat: string | undefined,
  cwd: string | undefined,
): StartingSend[] {
  return held
    .filter((entry) => entry.waking && sentIn(entry, chat, cwd))
    .map((entry) => ({
      id: entry.id,
      text: entry.text,
      attachments: entry.attachments,
      at: entry.at ?? 0,
      sentIn: { chat: entry.chat, visit: 0 },
    }));
}

/// `held` with `edit` applied to prompt `id`: new text and the images the edit kept.
export function editHeld(held: readonly TrustHeldPrompt[], id: string, edit: QueueEdit): TrustHeldPrompt[] {
  if (edit.op !== "update") return [...held];
  return held.map((entry) => {
    if (entry.id !== id) return entry;
    const kept = edit.images && new Set(edit.images);
    const attachments = kept
      ? entry.attachments.filter((attachment) => attachment.kind !== "image" || kept.has(attachment.id))
      : entry.attachments;
    return { ...entry, text: edit.text, attachments };
  });
}

type TrustHeldLatest = {
  send(entry: TrustHeldPrompt): Promise<string | undefined>;
  putBack(entries: TrustHeldPrompt[], behind?: boolean): void;
  refusedForTrust(error: unknown): boolean;
  keptElsewhere?(error: unknown): boolean;
  resent?(error: unknown): Promise<string | undefined>;
};

type TrustHeldNow = {
  held: TrustHeldPrompt[];
  chat: string | undefined;
  cwd: string | undefined;
  holds: boolean;
};

async function flushHeldPrompts({
  chat,
  cwd,
  now,
  latest,
  flushing,
  starting,
  going,
  released,
  pausedNewChat,
  setHeld,
  setRounds,
}: {
  chat: string | undefined;
  cwd: string | undefined;
  now: { current: TrustHeldNow };
  latest: { current: TrustHeldLatest };
  flushing: { current: boolean };
  starting: { current: boolean };
  going: { current: TrustHeldPrompt | undefined };
  released: { current: Set<string> };
  pausedNewChat: { current: number };
  setHeld: (update: (list: TrustHeldPrompt[]) => TrustHeldPrompt[]) => void;
  setRounds: (update: (count: number) => number) => void;
}) {
  // One at a time, each once acpmux took the previous. A new chat's first prompt starts it; the
  // rest go once its session shows.
  for (let sent = 0; chat !== undefined || sent === 0; sent++) {
    const shown = now.current;
    const entry = shown.held.find((item) => sentIn(item, chat, cwd));
    if (!entry || shown.holds || shown.chat !== chat || shown.cwd !== cwd) break;
    if (chat === undefined && pausedNewChat.current > 0) break;
    now.current = { ...shown, held: shown.held.filter((item) => item.id !== entry.id) };
    setHeld((list) => list.filter((item) => item.id !== entry.id));
    if (chat === undefined) starting.current = true;
    going.current = entry;
    try {
      const started = await latest.current.send(entry).catch(async (error: unknown) => {
        // Lost on a dropped connection: waits first in line for the host's resend, as the composer's own
        // send does (PaneComposer `resentAfterLoss`). None behind it goes first.
        const shownIn = await latest.current.resent?.(error);
        if (shownIn === undefined) throw error;
        return entry.chat ?? shownIn;
      });
      going.current = undefined;
      if (released.current.has(entry.id)) break;
      // A new chat's other prompts in that folder follow it into the session its start made, whatever
      // chat shows. Without that session they go back into the composer, not a second chat.
      if (chat === undefined) {
        const ours = (item: TrustHeldPrompt) => item.chat === undefined && item.cwd === entry.cwd;
        const rest = now.current.held.filter(ours);
        const bound = now.current.held.map((item) => (ours(item) && started ? { ...item, chat: started } : item));
        now.current = { ...now.current, held: started ? bound : now.current.held.filter((item) => !ours(item)) };
        setHeld((list) =>
          started
            ? list.map((item) => (ours(item) ? { ...item, chat: started } : item))
            : list.filter((item) => !ours(item)),
        );
        if (!started && rest.length) latest.current.putBack(rest);
      }
    } catch (error) {
      going.current = undefined;
      // Released by a quitting page: it is in a draft already.
      if (released.current.has(entry.id)) break;
      // Another chat showed before it went (`movedOn`): unsent, ticket unspent, it waits again first in
      // its own chat. A new chat's start that made a session binds it and its folder's backlog there.
      const moved = error as { moved?: unknown; session?: unknown } | null;
      if (moved?.moved === true) {
        const session = chat === undefined && typeof moved.session === "string" ? moved.session : undefined;
        const ours = (item: TrustHeldPrompt) => item.chat === undefined && item.cwd === entry.cwd;
        const bind = (list: TrustHeldPrompt[]) =>
          session ? list.map((item) => (ours(item) ? { ...item, chat: session } : item)) : list;
        now.current = { ...now.current, held: bind([entry, ...now.current.held]) };
        setHeld((list) => bind([entry, ...list]));
        break;
      }
      // Refused: ticket spent, so it goes back into the composer unless a harness switch already did
      // (harnessSwitch.ts). A trust refusal in a chat with a session leaves the rest waiting for the next
      // answer. Any other refusal, or any in a new chat (its start may have made a session the backlog
      // no longer shows in), gives the rest back in order: none goes ahead of a refused one.
      const handedBack =
        (error as { handedBack?: unknown } | null)?.handedBack === true ||
        latest.current.keptElsewhere?.(error) === true;
      const waits = chat !== undefined && latest.current.refusedForTrust(error);
      let rest: TrustHeldPrompt[] = [];
      if (!waits && now.current.held.length > 0) {
        const parted = partitionHeld(now.current.held, (item) =>
          chat === undefined ? item.chat === undefined && item.cwd === entry.cwd : item.chat === chat,
        );
        if (parted.taken.length > 0) {
          rest = parted.taken;
          const back = parted.ids;
          now.current = { ...now.current, held: parted.remaining };
          setHeld((list) => list.filter((item) => !back.has(item.id)));
        }
      }
      const given = handedBack ? rest : rest.length > 0 ? [entry, ...rest] : [entry];
      if (given.length) latest.current.putBack(given, handedBack);
      break;
    } finally {
      if (chat === undefined) starting.current = false;
    }
  }
  flushing.current = false;
  setRounds((count) => count + 1);
}

const EMPTY_STRINGS: string[] = [];

function partitionHeld(
  list: readonly TrustHeldPrompt[],
  match: (entry: TrustHeldPrompt) => boolean,
): { taken: TrustHeldPrompt[]; remaining: TrustHeldPrompt[]; ids: Set<string> } {
  const taken: TrustHeldPrompt[] = [];
  let remaining: TrustHeldPrompt[] | undefined;
  let ids: Set<string> | undefined;
  for (let i = 0; i < list.length; i += 1) {
    const item = list[i]!;
    if (match(item)) {
      if (!ids) {
        ids = new Set<string>();
        remaining = list.slice(0, i);
      }
      taken.push(item);
      ids.add(item.id);
    } else if (remaining) {
      remaining.push(item);
    }
  }
  return {
    taken,
    remaining: remaining ?? (list as TrustHeldPrompt[]),
    ids: ids ?? new Set<string>(),
  };
}

export function useTrustHeldPrompts({
  chat,
  cwd,
  holds,
  send,
  reserve,
  putBack,
  refusedForTrust,
  keptElsewhere,
  resent,
}: {
  /// The chat shown: its session, undefined for a new chat before its start.
  chat: string | undefined;
  /// The chat's folder, whose trust holds the prompts.
  cwd: string | undefined;
  /// The folder's trust holds prompts now (useFolderTrustAsk `blocked`).
  holds: boolean;
  /// Sends a held prompt; settles once acpmux took it (with the session a new chat's start made), or
  /// rejects with its refusal.
  send(entry: TrustHeldPrompt): Promise<string | undefined>;
  /// Reserves the current gesture for prompt `promptId` (`transport.gesture`).
  reserve(promptId: string): Promise<string | undefined>;
  /// A held prompt acpmux refused for another reason goes back into the composer.
  /// `behind`: after one a harness switch already gave back.
  putBack(entries: TrustHeldPrompt[], behind?: boolean): void;
  /// Whether a refusal is acpmux's trust gate: the prompt waits again.
  refusedForTrust(error: unknown): boolean;
  /// Whether a refused prompt stays in the chat (failed row with Retry): not given back.
  keptElsewhere?(error: unknown): boolean;
  /// A send a dropped connection lost before acpmux answered (lostPrompt.ts): the host's journal
  /// resends it under its own promptId. Settles with the session it showed in (counts as taken, flush
  /// goes on), or undefined when it never shows or was no loss: only then is it given back. Without
  /// this, the composer's copy was sent again while acpmux ran it from the journal (Leo, 2026-11-25:
  /// "that message got split up and queued").
  resent?(error: unknown): Promise<string | undefined>;
}) {
  const [held, setHeld] = useState<TrustHeldPrompt[]>([]);
  const latest = useRef({ send, putBack, refusedForTrust, keptElsewhere, resent });
  // What a flush reads before each prompt: removals/edits meanwhile, another chat shown, or the
  // folder held again.
  const now = useRef({ held, chat, cwd, holds });
  useLayoutEffect(() => {
    latest.current = { send, putBack, refusedForTrust, keptElsewhere, resent };
    now.current = { held, chat, cwd, holds };
  });
  const flushing = useRef(false);
  // Bumped when a flush ends, so prompts that came due meanwhile go.
  const [rounds, setRounds] = useState(0);

  /// A new chat's first held prompt is starting it: no other new chat's prompt goes meanwhile.
  const starting = useRef(false);
  /// The prompt being sent, until acpmux took or refused it (a quitting page keeps it, `release`).
  const going = useRef<TrustHeldPrompt | undefined>(undefined);
  /// Prompts a quitting page took out (`release`): a send of one settling later puts nothing back.
  const released = useRef(new Set<string>());
  /// Picks from the new chat still waiting for the chat they open (``pauseNewChat``): no new chat's
  /// prompt goes meanwhile, or it could land there.
  const pausedNewChat = useRef(0);

  useEffect(() => {
    if (holds || flushing.current || !held.some((entry) => sentIn(entry, chat, cwd))) return;
    // A new chat's first prompt is starting it: the rest wait for its session. A pick paused them.
    if (chat === undefined && (starting.current || pausedNewChat.current > 0)) return;
    flushing.current = true;
    void flushHeldPrompts({
      chat,
      cwd,
      now,
      latest,
      flushing,
      starting,
      going,
      released,
      pausedNewChat,
      setHeld,
      setRounds,
    });
  }, [holds, chat, cwd, held, rounds]);

  /// Holds a prompt sent now, with its send's gesture, in the chat shown or in `sentFrom` (chat and
  /// folder it was sent in, for a refusal after the person moved on). `waking`: waits for the chat's
  /// Cloud machine instead (cloudWake.ts), no ticket. `gesture`: a send the composer held for its
  /// files bound its Enter/click then (Composer `onBindSendGesture`); the prompt keeps that id and
  /// ticket and reserves none (a pasted image's upload may have spent the host's grant).
  const hold = useCallback(
    (
      text: string,
      attachments: ComposerAttachment[],
      sentFrom?: { chat: string | undefined; cwd: string | undefined },
      waking = false,
      gesture?: SendGesture,
    ) => {
      const id = gesture?.promptId ?? crypto.randomUUID();
      const ticket = gesture
        ? gesture.ticket.catch(() => undefined)
        : waking
          ? Promise.resolve(undefined)
          : reserve(id).catch(() => undefined);
      const entry: TrustHeldPrompt = {
        id,
        ...(sentFrom ?? { chat, cwd }),
        text,
        attachments,
        ticket,
        ...(waking ? { waking: true as const, at: Date.now() } : {}),
      };
      now.current = { ...now.current, held: [...now.current.held, entry] };
      setHeld((list) => [...list, entry]);
    },
    [chat, cwd, reserve],
  );

  const rowsInKept = useRef<{ held: TrustHeldPrompt[]; chat: string; rows: QueuedPrompt[] } | undefined>(undefined);
  // Same rows until a held prompt comes, goes or changes (the composer's snapshot keeps them).
  const rows = useMemo(() => heldQueueRows(held, chat, cwd), [held, chat, cwd]);
  // Every new chat's held text, whichever folder: the tab's one new chat keeps them.
  const newChatTexts = useMemo(() => {
    let out: string[] | undefined;
    for (let i = 0; i < held.length; i += 1) {
      const entry = held[i]!;
      if (entry.chat === undefined) {
        if (!out) out = [];
        out.push(entry.text);
      }
    }
    return out ?? EMPTY_STRINGS;
  }, [held]);
  return {
    /// Every held prompt, the same list until one comes, goes or changes (`wakingStartingSends`).
    all: held,
    /// The shown chat's held prompts, for the composer's queue.
    rows,
    /// A new chat's held prompt text, in order, for the host's copy of the tab's new chat.
    newChatTexts,
    hold,
    /// Whether `id` is a held prompt (its queue row's actions are the pane's).
    has: (id: string) => now.current.held.some((entry) => entry.id === id),
    /// Whether the chat shown has prompts held or going: a prompt sent now waits behind them.
    pending: () =>
      flushing.current || now.current.held.some((entry) => sentIn(entry, now.current.chat, now.current.cwd)),
    /// Whether any chat's prompt is held or going: a hidden page with one is not let go.
    holdsAny: () => flushing.current || now.current.held.length > 0,
    /// Takes every held prompt and the one going out, for a quitting page (`pane.wakeState`): their
    /// tickets end with it, so they go back into drafts. The one going may still reach acpmux; its draft
    /// copy is only a draft, never sent twice.
    release: () => {
      const all = going.current
        ? now.current.held.length > 0
          ? [going.current, ...now.current.held]
          : [going.current]
        : now.current.held.slice();
      going.current = undefined;
      for (const entry of all) released.current.add(entry.id);
      now.current = { ...now.current, held: [] };
      setHeld([]);
      return all;
    },
    /// Takes the shown chat's held prompts out, in order, for a start that leaves its folder (Trust's
    /// "continue without folder", #28198): they return to the composer first.
    takeShown: () => {
      const { chat: shownChat, cwd: shownCwd, held: currentHeld } = now.current;
      if (currentHeld.length === 0) return [];
      const parted = partitionHeld(currentHeld, (entry) => sentIn(entry, shownChat, shownCwd));
      if (parted.taken.length === 0) return parted.taken;
      const ids = parted.ids;
      now.current = { ...now.current, held: parted.remaining };
      setHeld((list) => list.filter((entry) => !ids.has(entry.id)));
      return parted.taken;
    },
    remove: (id: string) => {
      now.current = { ...now.current, held: now.current.held.filter((entry) => entry.id !== id) };
      setHeld((list) => list.filter((entry) => entry.id !== id));
    },
    edit: (id: string, edit: QueueEdit) => {
      now.current = { ...now.current, held: editHeld(now.current.held, id, edit) };
      setHeld((list) => editHeld(list, id, edit));
    },
    /// Holds every new chat's prompt for a pick waiting for the chat it opens; returns what resumes
    /// them (once). A pick that lands takes them first (``takeNewChat``); one that fails only resumes.
    pauseNewChat: () => {
      pausedNewChat.current += 1;
      let resumed = false;
      return () => {
        if (resumed) return;
        resumed = true;
        pausedNewChat.current -= 1;
        setRounds((count) => count + 1);
      };
    },
    /// Takes every new chat's held prompt out, in order, for a tab opening another chat: their text goes
    /// with the new chat's leftover (cmux#32276), none sent after. One going (a cancelled start not yet
    /// settled) is taken first, as `release` does: its send settling later puts nothing back.
    takeNewChat: () => {
      const inFlight = going.current?.chat === undefined ? going.current : undefined;
      if (inFlight) {
        going.current = undefined;
        released.current.add(inFlight.id);
      }
      const currentHeld = now.current.held;
      let taken: TrustHeldPrompt[] = [];
      if (currentHeld.length > 0) {
        const parted = partitionHeld(currentHeld, (entry) => entry.chat === undefined);
        if (parted.taken.length > 0) {
          taken = parted.taken;
          const ids = parted.ids;
          now.current = { ...now.current, held: parted.remaining };
          setHeld((list) => list.filter((entry) => !ids.has(entry.id)));
        }
      }
      return inFlight ? (taken.length > 0 ? [inFlight, ...taken] : [inFlight]) : taken;
    },
    /// The held prompts of chat `shownChat` as queue rows, for a chat shown under the id its tab recorded
    /// while unlisted (a waking Cloud machine, cloudWake.ts). Same rows until a prompt comes, goes or
    /// changes, as `rows` keeps them.
    rowsIn: (shownChat: string) => {
      const kept = rowsInKept.current;
      if (kept?.held === held && kept.chat === shownChat) return kept.rows;
      const next = heldQueueRows(held, shownChat, undefined);
      rowsInKept.current = { held, chat: shownChat, rows: next };
      return next;
    },
    /// Whether any prompt waits for a Cloud machine to wake (cloudWake.ts).
    wakingAny: () => now.current.held.some((entry) => entry.waking),
    /// Takes every prompt waiting for a Cloud machine out, in order: the wake failed, so they go back
    /// into the composer.
    takeWaking: () => {
      const currentHeld = now.current.held;
      if (currentHeld.length === 0) return [];
      const parted = partitionHeld(currentHeld, (entry) => Boolean(entry.waking));
      if (parted.taken.length === 0) return parted.taken;
      const ids = parted.ids;
      now.current = { ...now.current, held: parted.remaining };
      setHeld((list) => list.filter((entry) => !ids.has(entry.id)));
      return parted.taken;
    },
    /// The held prompt `id`, for an edit that takes it back into the composer.
    get: (id: string) => now.current.held.find((entry) => entry.id === id),
  };
}
