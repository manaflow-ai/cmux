import { isPersonSteerEvent } from "./personSteer";
import { records, sessionUpdate, startsTurn, type EventRecord } from "./records";
import { textFromContent } from "./toolItems";
import { stripLeakedSystemMessage } from "../conversation/leakedSystemMessage";

/// RFD 0199 step 4(b): the scroll rail's reply preview for a turn the prompt index did not carry one
/// for (an older daemon, or a turn its reply head missed). One bounded page after the prompt's seq is
/// read per turn; reads in flight for the same seq are one read; results stay in an LRU of
/// TURN_PREVIEWS per chat; a failed read backs off for that turn only, so one bad turn never stops
/// the next hover's read.

/// Kept previews per chat: a hover sweep across 10k ticks holds this many, not 10k.
export const TURN_PREVIEWS = 256;
/// The page read after a prompt: enough records and bytes to reach its reply's first words.
export const TURN_PREVIEW_RECORDS = 48;
export const TURN_PREVIEW_BYTES = 16 * 1024;
/// A turn's preview text cap: the index's reply head carries this many (promptHeads.ts REPLY_HEAD_CHARS).
export const TURN_PREVIEW_CHARS = 600;
/// A failed turn's first wait, doubled per failure up to the cap.
export const TURN_PREVIEW_RETRY_MS = 2_000;
export const TURN_PREVIEW_RETRY_CAP_MS = 60_000;

/// Reads made (`load`s that reached `read`), for the measure harness and tests.
export const turnPreviewStats = { reads: 0 };
const RAW_STEER_OPTS = { raw: true } as const;
const TRANSCRIPT_KINDS = ["transcript"];
const defaultNow = () => Date.now();
const compareBySeq = (a: EventRecord, b: EventRecord) => a.seq - b.seq;

/// Whether `event` opens the next rail prompt (turn opener or person-typed steer), ending the prior preview.
function stopsReplyPreview(event: EventRecord, withdrawn: ReadonlySet<string> | undefined): boolean {
  if (startsTurn(event)) return true;
  if (
    withdrawn !== undefined &&
    event.dir === "mux" &&
    event.kind === "user_message" &&
    event.msg?.steer === true &&
    typeof event.msg?.promptId === "string" &&
    withdrawn.has(event.msg.promptId)
  )
    return false;
  return isPersonSteerEvent(event, RAW_STEER_OPTS);
}

/// The start of the reply in PAGE (records after the prompt at PROMPT_SEQ): the first agent message's
/// chunks, joined up to TURN_PREVIEW_CHARS, stopping at the next turn or non-withdrawn person steer.
/// "" when the page holds no reply.
export function replyFromPage(page: readonly EventRecord[], promptSeq: number): string {
  const len = page.length;
  if (len === 0) return "";
  let withdrawn: Set<string> | undefined;
  let sorted = true;
  let hasChunk = false;
  let prevSeq = page[0]!.seq;
  for (let i = 0; i < len; i += 1) {
    const event = page[i]!;
    if (i > 0) {
      if (event.seq < prevSeq) sorted = false;
      prevSeq = event.seq;
    }
    const kind = event.kind;
    if (kind === "agent_message_chunk") {
      if (event.seq > promptSeq) hasChunk = true;
    } else if (kind === "steer_withdrawn" && event.dir === "mux") {
      const pid = typeof event.msg?.promptId === "string" ? event.msg.promptId : "";
      if (pid) {
        if (withdrawn === undefined) withdrawn = new Set();
        withdrawn.add(pid);
      }
    }
  }
  if (!hasChunk) return "";
  const ordered = sorted ? page : page.slice().sort(compareBySeq);
  let messageId: string | undefined;
  let text = "";
  const textLimit = TURN_PREVIEW_CHARS + 200;
  for (let i = 0; i < len; i += 1) {
    const event = ordered[i]!;
    if (event.seq <= promptSeq) continue;
    if (stopsReplyPreview(event, withdrawn)) break;
    if (event.kind !== "agent_message_chunk") continue;
    const update = sessionUpdate(event);
    if (!update) continue;
    const id = typeof update.messageId === "string" ? update.messageId : undefined;
    if (messageId === undefined) messageId = id;
    else if (id !== undefined && id !== messageId) break;
    text += textFromContent(update.content);
    if (text.length >= textLimit) break;
  }
  if (text.length === 0) return "";
  return stripLeakedSystemMessage(text).slice(0, TURN_PREVIEW_CHARS);
}

/// The `_acpmux/events` params for one turn's preview page.
export function turnPreviewParams(sessionId: string, promptSeq: number) {
  return {
    sessionId,
    afterSeq: promptSeq,
    limit: TURN_PREVIEW_RECORDS,
    maxBytes: TURN_PREVIEW_BYTES,
    kinds: TRANSCRIPT_KINDS,
  };
}

/// Reads an events answer into the preview text.
export const previewFromEvents = (result: { events?: unknown } | undefined, promptSeq: number) =>
  replyFromPage(records(result?.events as never), promptSeq);

type Failure = { tries: number; retryAt: number };

/// One chat's previews. `read` fetches a turn's text (undefined or a throw: failed).
export class TurnPreviews {
  private readonly kept = new Map<number, string>();
  private readonly inFlight = new Map<number, Promise<string | undefined>>();
  private readonly failed = new Map<number, Failure>();
  private newestKey: number | undefined;

  constructor(
    private readonly read: (seq: number) => Promise<string | undefined>,
    private readonly cap = TURN_PREVIEWS,
    private readonly now: () => number = defaultNow,
  ) {}

  get size(): number {
    return this.kept.size;
  }

  /// The kept preview for SEQ, made the newest (O(1): a Map keeps insertion order).
  get(seq: number): string | undefined {
    const text = this.kept.get(seq);
    if (text === undefined) return undefined;
    if (seq !== this.newestKey && this.kept.size > 1) {
      this.kept.delete(seq);
      this.kept.set(seq, text);
      this.newestKey = seq;
    }
    return text;
  }

  /// SEQ's preview: kept, the read already out for it, or one new read. Undefined while a failed
  /// read of SEQ backs off, or when the read failed; other seqs read on regardless.
  load(seq: number): Promise<string | undefined> {
    const kept = this.get(seq);
    if (kept !== undefined) return Promise.resolve(kept);
    const out = this.inFlight.get(seq);
    if (out) return out;
    const failure = this.failed.get(seq);
    if (failure && this.now() < failure.retryAt) return Promise.resolve(undefined);
    turnPreviewStats.reads += 1;
    const read = Promise.resolve()
      .then(() => this.read(seq))
      .then(
        (text) => {
          if (text === undefined) return this.fail(seq);
          this.failed.delete(seq);
          this.keep(seq, text);
          return text;
        },
        () => this.fail(seq),
      )
      .finally(() => this.inFlight.delete(seq));
    this.inFlight.set(seq, read);
    return read;
  }

  private keep(seq: number, text: string) {
    if (this.kept.has(seq)) this.kept.delete(seq);
    this.kept.set(seq, text);
    this.newestKey = seq;
    while (this.kept.size > this.cap) {
      const oldest = this.kept.keys().next().value!;
      this.kept.delete(oldest);
      if (oldest === this.newestKey) this.newestKey = undefined;
    }
  }

  private fail(seq: number): undefined {
    const tries = (this.failed.get(seq)?.tries ?? 0) + 1;
    const wait = Math.min(TURN_PREVIEW_RETRY_CAP_MS, TURN_PREVIEW_RETRY_MS * 2 ** (tries - 1));
    this.failed.set(seq, { tries, retryAt: this.now() + wait });
    // The failure map stays bounded too: a sweep over failing turns keeps at most `cap` of them.
    while (this.failed.size > this.cap) this.failed.delete(this.failed.keys().next().value!);
    return undefined;
  }
}
