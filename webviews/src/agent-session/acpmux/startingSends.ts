// Prompts sent while a new chat starts. A slow start (a remote machine, an agent slow to come up)
// once held the first prompt in the composer under a spinner, and the next Send only said it was
// still sending (Leo, 2026-10-21: "what would be better is if potentially, like, we just have them
// send out as, like, queued up stuff, right? ... and then you can just keep on sending messages").
// Each prompt now leaves the composer at once and shows as a queued row; they go out one by one, in
// the order they were sent, each once acpmux took the one before. A refused one comes back to the
// composer with every prompt behind it, so nothing is lost and nothing goes out of order.
import type { ComposerAttachment } from "./attachments";
import { isBehindSend, settleAllBehindSend } from "./composer/sendBehind";
import { attachedImages, queuedInlineParts, sentRowContent } from "./direct";
import type { SendGesture } from "./heldPrompt";
import { carryInline, inlinePlainText, inlinePrompt } from "./inlinePrompt";
import type { AcpmuxRow, AcpmuxSnapshot, QueuedPrompt } from "./model";

/// `at`: when it was sent (Date.now()). `sentIn`: the chat shown when it was sent (`StartingPlace`).
export type StartingSend = {
  id: string;
  text: string;
  attachments: ComposerAttachment[];
  at: number;
  sentIn: StartingPlace;
  /// Drawn as a sent row of the transcript from the send, not as a queued row: a prompt sent to a
  /// chat whose agent is idle that waits only for acpmux to connect (Leo, 2026-11-17: "make it look
  /// like it's sent or just send it").
  asSent?: boolean;
  /// Steered from its queued row (`StartingSends.steer`): the transcript's sent row from that press,
  /// wherever it is in line, and it goes as a steer.
  steer?: true;
};
/// Where the pane is: the chat it shows (none: a new chat not started yet) and its visit, the
/// client's `selectionToken`, which moves on every selection.
export type StartingPlace = { chat?: string; visit: number };

/// A prompt waiting for the new chat as its queued row draws it, as a prompt acpmux queued draws:
/// its words, and its images under them from the pane's own bytes. Never the draft's text as it is,
/// whose attachments are tokens of their ids: an image pasted into a new chat's first prompt read as
/// its UUID until the chat took it (#41016).
export function startingQueueEntry(row: Pick<StartingSend, "id" | "text" | "attachments">): QueuedPrompt {
  const images = attachedImages(row.attachments);
  const inlineParts = queuedInlineParts(row.attachments, inlinePrompt(row.text, row.attachments)?.parts);
  return {
    id: row.id,
    prompt: inlinePlainText(row.text, row.attachments),
    sending: true,
    ...(images.length ? { images } : {}),
    ...(inlineParts?.length ? { inlineParts } : {}),
  };
}
/// `lost`: an edit saved while the prompt was going, which comes back only once it went.
/// `gesture`: the Enter or click the composer bound to it while it held it for its files.
/// `sent`: its send read `steered` (the moment it went to acpmux): a Steer pressed after that is too late.
type Item = StartingSend & { going: boolean; sent?: boolean; lost?: string; gesture?: SendGesture };
/// Sends a queued prompt, with the gesture its send bound, if any, and under its row's id (`id`),
/// so the chat's own row for it is the row drawn here. `steered`: read once, at the moment the send
/// goes to acpmux (after the sends before it were taken): whether its row's Steer was pressed by then.
type Go = (
  text: string,
  attachments: ComposerAttachment[],
  gesture?: SendGesture,
  steered?: () => boolean,
  id?: string,
) => Promise<unknown>;

export class StartingSends {
  private items: Item[] = [];
  private restoring = false;
  private unsaved: StartingSend[] = [];
  /// Rows a refusal gave back to the composer.
  private returned = new Set<string>();
  private tail: Promise<void> = Promise.resolve();

  /**
   * `changed` gets the rows to show, oldest first, whenever they change. `giveBack` puts a prompt
   * back in the composer, before what it holds (Composer `restore`); `error` is the refusal of the
   * prompt that was refused, none for those behind it.
   */
  constructor(
    private readonly changed: (rows: readonly StartingSend[]) => void,
    private readonly giveBack: (text: string, attachments: ComposerAttachment[], error?: unknown) => void,
    /// Where the pane is now: each prompt added keeps where it was sent.
    private readonly place: () => StartingPlace,
    private readonly recovery?: {
      started: () => { sessionId: string; visit: number } | undefined;
      alreadyReturned: (error: unknown) => boolean;
      saveDrafts: (rows: readonly StartingSend[]) => Promise<unknown>;
    },
  ) {}

  /** The prompts waiting or going, oldest first. */
  get rows(): readonly StartingSend[] {
    return this.items.map(({ id, text, attachments, at, sentIn, asSent, steer }) => ({
      id,
      text,
      attachments,
      at,
      sentIn,
      ...(asSent ? { asSent } : {}),
      ...(steer ? { steer } : {}),
    }));
  }
  /** Some prompt has not been taken yet: a prompt sent now waits behind it. */
  get busy(): boolean {
    return this.restoring || this.unsaved.length > 0 || this.items.length > 0;
  }
  /** Whether `id` names one of these rows rather than a prompt in acpmux's queue. */
  owns(id: string): boolean {
    return this.items.some((item) => item.id === id);
  }

  /**
   * An edit of row `id` that could not be saved (ComposerQueue `onLost`). Its text goes back to the
   * composer once the prompt went; never when a refusal gave the prompt back, which is there already.
   */
  lost(id: string, text: string) {
    if (this.returned.has(id)) return;
    const item = this.items.find((each) => each.id === id);
    if (item) item.lost = text;
    else this.giveBack(text, []);
  }

  /**
   * Adds a prompt; `go` sends it and settles once acpmux took it, or rejects when it was refused.
   * `gesture`: the Enter or click the composer bound to a send it held for its files (a pasted
   * image's upload may have spent the host's grant since); `go` gets it with the prompt.
   */
  /// `id`: the prompt id its send goes with, so the chat's own row for it keeps the row drawn here
  /// (`withStartingPrompt`).
  /// `sent`: its prompt already went to the host, so its row's Steer is acpmux's queue edit.
  /// `asSent`: whether its row is the transcript's (`StartingSend`). `steer`: a steer (Return mid-turn)
  /// that waits only for acpmux to take the prompts before it: its sent row from the send, as a
  /// steered row (`steer`), never a queued row first.
  add(
    text: string,
    attachments: ComposerAttachment[],
    go: Go,
    gesture?: SendGesture,
    id?: string,
    { asSent, steer, sent }: { asSent?: boolean; steer?: boolean; sent?: boolean } = {},
  ) {
    const item: Item = {
      id: id ?? `starting-${crypto.randomUUID()}`,
      text,
      attachments,
      at: Date.now(),
      sentIn: this.place(),
      going: false,
      ...(gesture ? { gesture } : {}),
      ...(asSent ? { asSent: true } : {}),
      ...(steer ? { steer: true as const } : {}),
      // Already handed to the host (its `go` only waits for acpmux to take it): Steer is acpmux's.
      ...(sent ? { sent: true } : {}),
    };
    this.items.push(item);
    this.emit();
    this.tail = this.tail.then(() => this.run(item, go));
  }

  /**
   * Steer on row `id` (ComposerQueue's Steer): in one step the row leaves the queue and is the
   * transcript's sent row (`withStartingPrompt`), and the prompt goes as a steer into the running turn, as soon
   * as acpmux took the prompts sent before it, never as a queued prompt first (Leo, 2026-11-30:
   * "there are these weird two step processes like it sends a queued message then steers afterwards
   * instead of just sending the steered thing from the satart"). False once it went: a second press
   * sends nothing again.
   */
  steer(id: string): boolean {
    // A row whose send waits for acpmux to take the ones before it is `going` but not sent yet: it
    // still becomes a steer. Once its send read the flag it went as it was.
    const item = this.items.find((each) => each.id === id && !each.sent);
    if (!item || item.steer) return false;
    item.steer = true;
    this.emit();
    return true;
  }

  /** Withdraws a prompt that has not gone yet; false once it went. */
  remove(id: string): boolean {
    const index = this.items.findIndex((item) => item.id === id && !item.going);
    if (index < 0) return false;
    this.items.splice(index, 1);
    this.emit();
    return true;
  }

  /**
   * Changes the text of a prompt that has not gone yet (its row's words, `startingQueueEntry`): its
   * attachments keep their places in it. False once it went.
   */
  edit(id: string, text: string): boolean {
    const item = this.items.find((each) => each.id === id && !each.going);
    if (!item) return false;
    item.text = carryInline(item.text, text, item.attachments);
    // A pasted or text chip's text is in the edited words now (the row shows it inline): its chip
    // goes, or the prompt would carry that text twice, the chip's copy after the words.
    item.attachments = item.attachments.filter(
      (attachment) => attachment.kind !== "pasted" && attachment.kind !== "text",
    );
    this.emit();
    return true;
  }

  /** Draft storage was unavailable. Return the batch once, only in its own chat. */
  restoreHere() {
    if (!this.unsaved.length) return;
    const here = startingIn(this.unsaved, this.place(), this.recovery?.started());
    this.unsaved = this.unsaved.filter((row) => !here.includes(row));
    for (const row of [...here].reverse()) this.giveBack(row.text, row.attachments);
  }

  private async saveAway(rows: readonly StartingSend[]) {
    // Save each destination separately. A failed read in one chat must neither
    // duplicate the others nor reject the queue tail and block every later send.
    const groups = new Map<string | undefined, StartingSend[]>();
    for (const row of rows) {
      const chat = row.sentIn.chat;
      const group = groups.get(chat) ?? [];
      group.push(row);
      groups.set(chat, group);
    }
    await Promise.all(
      [...groups.values()].map(async (group) => {
        try {
          await this.recovery?.saveDrafts(group);
        } catch {
          this.unsaved.push(...group);
          this.restoreHere();
        }
      }),
    );
  }

  private async run(item: Item, go: Go) {
    // Removed, or given back with a refused prompt before it.
    if (!this.items.includes(item)) return;
    try {
      item.going = true;
      const steered = () => {
        item.sent = true;
        return item.steer === true;
      };
      await go(item.text, item.attachments, item.gesture, steered, item.id);
    } catch (error) {
      // Remove the refused batch from the queue, but keep the page alive until the
      // completed files and words are back in a composer or saved together.
      const index = this.items.indexOf(item);
      const back = this.rows.slice(index);
      this.items.splice(index);
      for (const each of back) this.returned.add(each.id);
      this.restoring = true;
      this.emit();
      try {
        if (this.recovery?.alreadyReturned(error)) back.shift();
        const firstStart = this.recovery?.started();
        for (const each of back) {
          if (!each.attachments.some(isBehindSend)) continue;
          const settled = await settleAllBehindSend(each.attachments);
          const ready = new Map(settled.attachments.map((chip) => [chip.id, chip]));
          each.attachments = each.attachments.map(
            (chip) => ready.get(chip.id) ?? { ...chip, attachmentError: settled.error },
          );
        }
        // The person may have moved while a later prompt was still attaching.
        // Match a new chat to the session it acquired, even if another start followed.
        const started = this.recovery?.started();
        for (const each of back) {
          if (each.sentIn.chat) continue;
          const owner = firstStart?.visit === each.sentIn.visit ? firstStart : started;
          if (owner?.visit === each.sentIn.visit) each.sentIn = { ...each.sentIn, chat: owner.sessionId };
        }
        const here = this.recovery ? startingIn(back, this.place(), started) : back;
        // Composer restore prepends. Draft storage takes the whole batch oldest first.
        for (const each of [...here].reverse())
          this.giveBack(each.text, each.attachments, each.id === item.id ? error : undefined);
        if (here.length !== back.length) await this.saveAway(back.filter((each) => !here.includes(each)));
      } finally {
        this.restoring = false;
      }
      return;
    }
    this.items.splice(this.items.indexOf(item), 1);
    this.emit();
    if (item.lost) this.giveBack(item.lost, []);
  }

  private emit() {
    this.changed(this.rows);
  }
}

/// The row a starting prompt draws as: the one the chat's client draws for it once it went
/// (direct.ts `sendNow`, `local-<promptId>`), so it stays the same row, and pending, so the
/// Thinking line draws under it in its start look (conversation/turns.ts `waiting`).
/// Its text, pastes, inline parts and images are the ones that row draws (direct/queue.ts `sentRowContent`).
function startingRow(send: StartingSend): AcpmuxRow {
  return {
    id: `local-${send.id}`,
    version: 0,
    at: send.at,
    kind: "user",
    ...sentRowContent(send.text, send.attachments),
    pending: true,
    queued: send.id,
  };
}

/**
 * A new chat's first prompt is its first row from the send, while the chat still starts: it
 * leaves the composer for the transcript in one move, with its Thinking line, instead of waiting
 * as a queued row that jumps into the transcript once the agent is up (Leo, 2026-11-09: "there's
 * the gap between when you send off a message versus otherwise, like it's like there's a one-two
 * discontinuity"). Prompts sent after it wait in the queue, as they do behind any running turn.
 * Once the chat's client draws that prompt's row (the same id) it is the client's.
 */
export function withStartingPrompt(raw: AcpmuxSnapshot, starting: readonly StartingSend[]): AcpmuxSnapshot {
  const first = starting[0];
  if (!first) return raw;
  // A prompt sent to an idle chat that waits for acpmux to connect (`asSent`) is its sent row from
  // the send, as is each sent the same way right behind it, until the client draws each. A row
  // steered from the queue (`steer`) is its sent row from that press wherever it is in line: it
  // waits only for acpmux to take the prompts before it, never as a queued row (Leo, 2026-11-30).
  // A new chat's first prompt is its first row too, while the chat has none of the person's yet.
  const opens = !first.asSent && !raw.rows.some((row) => row.kind === "user");
  const drawn = new Set(raw.rows.map((row) => row.id));
  let leading = true;
  const sent: AcpmuxRow[] = [];
  for (const send of starting) {
    leading &&= send.asSent === true;
    const shows = leading || send.steer === true || (opens && send === first);
    if (shows && !drawn.has(`local-${send.id}`)) sent.push(startingRow(send));
  }
  return sent.length ? { ...raw, rows: [...raw.rows, ...sent] } : raw;
}

/**
 * Prompts sent while the chat's Cloud machine wakes (cloudWake.ts, held by trustHeld.ts `waking`) are
 * the transcript's rows from the send, pending, as a sent prompt is: never a box stacked on the
 * composer while the machine resumes (cmux#57136). Each is drawn under the id the chat's client gives
 * it once it goes (`local-<promptId>`: the held send keeps its prompt id), so it stays the same row,
 * and once the client draws that row it is the client's.
 */
export function withWakingPrompts(raw: AcpmuxSnapshot, waking: readonly StartingSend[]): AcpmuxSnapshot {
  if (!waking.length) return raw;
  const drawn = new Set(raw.rows.map((row) => row.id));
  const added = waking
    .filter((send) => !drawn.has(`local-${send.id}`))
    .map((send) => ({
      ...startingRow(send),
      // Its own small status, at once: the machine wakes for it (PromptDelivery.tsx `pendingLabel`).
      delivery: {
        state: "sending" as const,
        promptId: send.id,
        sessionId: send.sentIn.chat ?? "",
        sentAt: send.at,
        waitingForMachine: true,
      },
    }));
  return added.length ? { ...raw, rows: [...raw.rows, ...added] } : raw;
}

/**
 * The starting prompts the chat shown draws: those sent in it, and, in the chat a new chat took,
 * those sent in that new chat before it took its session (`started`: the client's `startedChat`).
 * Never another chat's: one opened while a new chat still starts has its own transcript and queue,
 * and an empty one would otherwise draw the new chat's first prompt as its own.
 */
export function startingIn(
  starting: readonly StartingSend[],
  here: StartingPlace,
  started: { sessionId: string; visit: number } | undefined,
): readonly StartingSend[] {
  const shown = starting.filter(({ sentIn }) =>
    sentIn.chat
      ? sentIn.chat === here.chat
      : here.chat
        ? started?.sessionId === here.chat && started.visit === sentIn.visit
        : sentIn.visit === here.visit,
  );
  return shown.length === starting.length ? starting : shown;
}

/// The starting prompts the composer's queue still draws: not one the transcript draws.
export function queuedStartingSends(
  starting: readonly StartingSend[],
  rows: readonly AcpmuxRow[],
): readonly StartingSend[] {
  if (!starting.length) return starting;
  const drawn = new Set(rows.map((row) => row.id));
  return starting.filter((send) => !drawn.has(`local-${send.id}`));
}
