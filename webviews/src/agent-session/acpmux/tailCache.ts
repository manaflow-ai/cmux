// What a chat's last read left, so reopening draws it on the open's frame, not after acpmux's attach
// round trip (Leo 2026-10-20: a chat "should be instant if cached").
//
// The page keeps `keptTails` for chat switches within a pane. A NEW TAB is a new page with an empty
// map, so the page also hands each tail to the app host (`chat.tail`) and asks it before attaching
// (`chat.tail.get`). On a memory miss the host forwards the local daemon's bounded persisted peer
// snapshot, so an app restart doesn't make a remote chat wait for its connection.
//
// A host without these ops (page outside the app, gallery, older app) is no failure: the chat opens cold.
import { peerCopyTail, type PeerCopy } from "./peerCopy";
import { postNative } from "./native";
import type { EventRecord } from "./eventRecord";
import { startsTurn } from "./direct/records";
import type { QueuedPrompt } from "./model";

/// A chat as the page last read it. Its *past* is drawn on the next open; what it is *doing* is not
/// (direct.ts `drawKeptTail`).
export type KeptTail = {
  peerCopy?: PeerCopy;
  events: EventRecord[];
  summary: Record<string, any> | undefined;
  turnOpener: EventRecord | undefined;
  historyExhausted: boolean;
  queue: QueuedPrompt[];
  configSeq: number;
  usageFromSeq: number;
  /// A fork's tail drawn from its parent chat (forkTail.ts): the seq it branched at, through which its
  /// attach checks these rows against acpmux's own page of the fork.
  forkedThrough?: number;
};

/// Chats whose tail is kept, and events kept per chat: only the newest, as many as an attach page
/// holds, so a visit that paged in megabytes of older history isn't what the next open keeps. A
/// truncated tail is no longer a whole transcript, so the chat can load older history again.
const KEPT_TAILS = 20;
/// Chats read ahead (``rememberReadAhead``): recent chats and ones asked for ahead of a press (a
/// hover, the host's `chat.prefetch`). A separate tier so reading ahead never evicts a chat the reader
/// opened from ``keptTails``; opening moves a chat to that tier. Page memory only, except for a
/// sidebar-hovered chat (`shareReadAhead`).
const READ_AHEAD_TAILS = 24;
export const KEPT_EVENTS = 400;
/// Most of a tail that crosses to the host, newest first. The host bounds bytes as well as records,
/// since 400 records can be megabytes of pasted text. With the chat cap that is at most ``KEPT_TAILS``
/// chats, about 5 MiB, for all tabs at once. A chat whose newest record alone is larger hands over
/// nothing and opens cold in the next tab.
const HOST_TAIL_BYTES = 256 * 1024;
/// Longest an open waits on the host for a tail. The host answers in memory; this only keeps a
/// non-answering host from holding a chat up, like `SCROLL_ANCHOR_READ_MS` (App.tsx).
const HOST_TAIL_READ_MS = 250;

/// Byte caps for in-page tail caches so a shared CEF renderer hosting many agent tabs does not
/// accumulate hundreds of megabytes of raw `EventRecord` payloads in V8 heap.
export const KEPT_TAILS_MAX_BYTES = 8 * 1024 * 1024;
export const READ_AHEAD_TAILS_MAX_BYTES = 4 * 1024 * 1024;
/// Byte cap for non-active tails kept while a tab is hidden (active chat is always preserved).
export const HIDDEN_KEPT_TAILS_MAX_BYTES = 1 * 1024 * 1024;

const keptTails = new Map<string, KeptTail>();
const keptTailBytes = new Map<string, number>();
let keptTailTotalBytes = 0;
/// Tails read ahead, least recently read first; handed to the host only for a hover (`shareReadAhead`).
const readAheadTails = new Map<string, KeptTail>();
const readAheadTailBytes = new Map<string, number>();
let readAheadTailTotalBytes = 0;

/// Fast zero-allocation approximate JSON byte size for a `KeptTail` (stops once `cap` is exceeded).
function estimateValueBytes(value: unknown, cap: number, depth: number): number {
  if (value === null || value === undefined) return 4;
  switch (typeof value) {
    case "string":
      return value.length + 2;
    case "number":
      return 10;
    case "boolean":
      return 5;
    case "object": {
      if (depth > 12) return 32;
      let total = 2;
      if (Array.isArray(value)) {
        for (let i = 0; i < value.length; i += 1) {
          total += estimateValueBytes(value[i], cap - total, depth + 1) + 1;
          if (total > cap) return total;
        }
        return total;
      }
      for (const key in value as Record<string, unknown>) {
        if (!Object.prototype.hasOwnProperty.call(value, key)) continue;
        total += key.length + 4 + estimateValueBytes((value as Record<string, unknown>)[key], cap - total, depth + 1);
        if (total > cap) return total;
      }
      return total;
    }
    default:
      return 0;
  }
}

function estimateTailBytes(tail: KeptTail, cap = KEPT_TAILS_MAX_BYTES): number {
  return estimateValueBytes(tail, cap + 1, 0);
}

function deleteKeptTail(sessionId: string): void {
  const prev = keptTailBytes.get(sessionId);
  if (prev !== undefined) {
    keptTailBytes.delete(sessionId);
    keptTailTotalBytes = Math.max(0, keptTailTotalBytes - prev);
  }
  keptTails.delete(sessionId);
}

function deleteReadAheadTail(sessionId: string): void {
  const prev = readAheadTailBytes.get(sessionId);
  if (prev !== undefined) {
    readAheadTailBytes.delete(sessionId);
    readAheadTailTotalBytes = Math.max(0, readAheadTailTotalBytes - prev);
  }
  readAheadTails.delete(sessionId);
}

function putKeptTail(sessionId: string, tail: KeptTail): void {
  deleteReadAheadTail(sessionId);
  deleteKeptTail(sessionId);
  const bytes = estimateTailBytes(tail, KEPT_TAILS_MAX_BYTES);
  keptTails.set(sessionId, tail);
  keptTailBytes.set(sessionId, bytes);
  keptTailTotalBytes += bytes;
  // ends: each pass deletes the oldest key, down to KEPT_TAILS and KEPT_TAILS_MAX_BYTES (keeping newest).
  while (keptTails.size > KEPT_TAILS || (keptTails.size > 1 && keptTailTotalBytes > KEPT_TAILS_MAX_BYTES)) {
    const oldest = keptTails.keys().next().value;
    if (oldest === undefined || oldest === sessionId) break;
    deleteKeptTail(oldest);
  }
}

function putReadAheadTail(sessionId: string, tail: KeptTail): void {
  deleteReadAheadTail(sessionId);
  const bytes = estimateTailBytes(tail, READ_AHEAD_TAILS_MAX_BYTES);
  readAheadTails.set(sessionId, tail);
  readAheadTailBytes.set(sessionId, bytes);
  readAheadTailTotalBytes += bytes;
  // ends: each pass deletes the oldest key, down to READ_AHEAD_TAILS and READ_AHEAD_TAILS_MAX_BYTES.
  while (
    readAheadTails.size > READ_AHEAD_TAILS ||
    (readAheadTails.size > 1 && readAheadTailTotalBytes > READ_AHEAD_TAILS_MAX_BYTES)
  ) {
    const oldest = readAheadTails.keys().next().value;
    if (oldest === undefined || oldest === sessionId) break;
    deleteReadAheadTail(oldest);
  }
}

/// Drops speculative read-ahead tails and trims off-chat kept tails when a tab goes hidden in a
/// shared renderer, always preserving `keepSessionId` so returning to the tab stays instant.
export function trimTailCacheForHidden(keepSessionId?: string): void {
  readAheadTails.clear();
  readAheadTailBytes.clear();
  readAheadTailTotalBytes = 0;
  // ends: each pass drops an older non-active kept tail until within HIDDEN_KEPT_TAILS_MAX_BYTES.
  for (const id of keptTails.keys()) {
    if (keptTailTotalBytes <= HIDDEN_KEPT_TAILS_MAX_BYTES) break;
    if (id === keepSessionId) continue;
    deleteKeptTail(id);
  }
}

/// Current in-page tail cache occupancy (tests & benchmarks).
export function tailCacheStats(): {
  keptCount: number;
  keptBytes: number;
  readAheadCount: number;
  readAheadBytes: number;
} {
  return {
    keptCount: keptTails.size,
    keptBytes: keptTailTotalBytes,
    readAheadCount: readAheadTails.size,
    readAheadBytes: readAheadTailTotalBytes,
  };
}
/// One host read per chat at a time, so a prefetch and the read awaiting it share one round trip.
const reading = new Map<string, Promise<KeptTail | undefined>>();
/// How far this page has shown each chat: the newest record of the last tail a client kept, and the
/// chat's generation (`createdAt`). An older copy is never drawn again (`olderThanShown`): one source
/// wins, so a reconnect can't put a saved copy over the live chat already seen (Leo, 2026-11-12: the
/// chat flipped between "49 stopped" and an old "32 stopped" on every reconnect). Bounded like the
/// tails; a chat whose tails were both dropped opens on whatever copy is left rather than blank.
const shownThrough = new Map<string, { through: number; generation: unknown }>();
const SHOWN_CHATS = KEPT_TAILS;

/// The newest record a tail draws: its newest event, or how far its Mac's copy covers.
function tailThrough(tail: KeptTail): number {
  return Math.max(tail.events.at(-1)?.seq ?? 0, tail.peerCopy?.lastSeq ?? 0);
}

/// A client's own tail is what it had on screen, so it sets the mark even below an older one: a
/// journal that went backwards (hard-stopped machine) is read again as acpmux holds it.
function noteShown(sessionId: string, tail: KeptTail): void {
  shownThrough.delete(sessionId);
  shownThrough.set(sessionId, { through: tailThrough(tail), generation: tail.summary?.createdAt });
  // ends: each pass deletes the oldest key, down to SHOWN_CHATS
  while (shownThrough.size > SHOWN_CHATS) shownThrough.delete(shownThrough.keys().next().value!);
}

/// True when `tail` is older than what this page already showed, so drawing it would take the reader
/// back (direct.ts `drawKeptTail` refuses it and waits for acpmux's attach). A tail of another
/// generation is not compared.
export function olderThanShown(sessionId: string, tail: KeptTail): boolean {
  const held = shownThrough.get(sessionId);
  if (!held || held.generation !== tail.summary?.createdAt) return false;
  return tailThrough(tail) < held.through;
}

/// The tail this page holds for `sessionId`, if it read the chat or took it from the host.
export function keptTail(sessionId: string): KeptTail | undefined {
  return keptTails.get(sessionId) ?? readAheadTails.get(sessionId);
}

/// The read-ahead tail of `sessionId`, only while no opened tail is kept (the one `rememberReadAhead`
/// would replace).
export function readAheadTail(sessionId: string): KeptTail | undefined {
  return keptTails.has(sessionId) ? undefined : readAheadTails.get(sessionId);
}

/// Keeps a read-ahead tail in this page only. A tail this page read itself is newer and kept.
export function rememberReadAhead(sessionId: string, tail: KeptTail): void {
  if (keptTails.has(sessionId)) return;
  putReadAheadTail(sessionId, tail);
}

/// Hands this page's tail of `sessionId` to the host for a chat a rested sidebar hover says is likely
/// next (hoverPrefetch.ts): the click opens it in a new tab, which draws the host's tail
/// (`readHostTail`) before its attach answers. The only read-ahead tail that crosses to the host: a
/// hover is a person's guess. Bounded as every hand-over (`writeHostTail`). False when the page holds
/// no tail.
///
/// Never older than the host's: another tab may have handed it a newer read, and a hover must not
/// replace it. So the write is `ifNewer`: the host compares and keeps in one step (AgentPaneTailCache
/// `rememberIfNewer`), keeping its own on a tie, with no race between pages.
export function shareReadAhead(sessionId: string): boolean {
  const tail = keptTail(sessionId);
  if (!tail) return false;
  writeHostTail(sessionId, tail, true);
  return true;
}

/// Keeps `tail` for this chat's next open, here and in the app host.
///
/// `forThisPage` is false when the reading client is going away (`close`, `pagehide`): the host's copy
/// outlives the page, so the map gains no new chat behind a dead client (it still refreshes one it holds).
///
/// With a host, the next client reads at most what the map held: `writeHostTail`'s byte bound may cut
/// rows (older turns stay loadable), and the host's chat cap is shared by all pages where `KEPT_TAILS`
/// is per page, so the copy can be gone and the chat opens cold. That colder draw is the trade. It
/// matters with no host (outside the app, gallery, test) or when the tail was cut to nothing: the map
/// would be the only copy, and a later client would draw rows it never read and can't stand behind,
/// which `forgetTail` prevents after a failed attach.
///
/// A client going away still replaces a tail already held: that one is older, and the next client after
/// a lost connection draws the map's tail while connecting (direct.ts `drawTailWhileConnecting`).
/// Left behind, it drew the old chat, then the current one, once per dropped connection.
export function rememberTail(
  sessionId: string,
  tail: KeptTail,
  forThisPage = true,
  toHost = true,
  /// A chat switch's hand-over of the chat it left (direct.ts `selectOnce`): sent after the switch's
  /// frame paints (`writeHostTailSoon`).
  hostAfterPaint = false,
): void {
  noteShown(sessionId, tail);
  if (!forThisPage && readAheadTails.has(sessionId)) putReadAheadTail(sessionId, tail);
  if (forThisPage || keptTails.has(sessionId)) {
    putKeptTail(sessionId, tail);
  }
  // `toHost` false: the caller hands it over in its own request (`TailHandOver`).
  if (toHost && hostAfterPaint) writeHostTailSoon(sessionId, tail);
  else if (toHost) writeHostTail(sessionId, tail);
}

/// Hand-overs a chat switch put off until its frame painted, newest per chat, oldest first.
const hostTailsSoon = new Map<string, KeptTail>();
let hostTailsSoonScheduled = false;

/// Hands `tail` to the host after the current frame paints. Bounding it (`hostTailOf`: every record's
/// JSON length) cost a long chat's switch 4-5 ms before the new chat could paint (settled-page.bench.ts
/// chat_switch). An immediate `writeHostTail` sends these first, keeping host order; `forgetTail` drops
/// a forgotten chat's. A hidden page paints no frame, so a timeout sends them.
function writeHostTailSoon(sessionId: string, tail: KeptTail): void {
  hostTailsSoon.delete(sessionId);
  hostTailsSoon.set(sessionId, tail);
  if (hostTailsSoonScheduled) return;
  hostTailsSoonScheduled = true;
  const flush = () => {
    if (!hostTailsSoonScheduled) return;
    flushHostTailsSoon();
  };
  if (typeof requestAnimationFrame === "function") requestAnimationFrame(() => setTimeout(flush, 0));
  setTimeout(flush, HOST_TAIL_SOON_MS);
}

/// Longest a put-off hand-over waits for a frame (a hidden page draws none).
const HOST_TAIL_SOON_MS = 250;

function flushHostTailsSoon(): void {
  hostTailsSoonScheduled = false;
  if (hostTailsSoon.size === 0) return;
  const tails = [...hostTailsSoon];
  hostTailsSoon.clear();
  for (const [sessionId, tail] of tails) writeHostTail(sessionId, tail);
}

/// A chat this page no longer stands behind (acpmux purged it, or an attach failed): its next open
/// reads acpmux again, in this tab and the next.
export function forgetTail(sessionId: string): void {
  hostTailsSoon.delete(sessionId);
  deleteKeptTail(sessionId);
  shownThrough.delete(sessionId);
  deleteReadAheadTail(sessionId);
  reading.delete(sessionId);
  void callHost("chat.tail", { sessionId }).catch(() => undefined);
  // Its drawn copy (chatSnapshot/) goes too, so the next launch draws no frame of it. `savedAt`: a
  // copy captured before this and arriving after is never kept.
  void callHost("chat.snapshot.put", { sessionId, savedAt: Date.now() }).catch(() => undefined);
}

/// Asks the host for this chat's tail and keeps the answer, so a cold page can draw a chat another tab
/// read. Resolves undefined when there is none or no host (page outside the app).
///
/// A cache is never allowed to hold up an open, so the read is raced against HOST_TAIL_READ_MS:
/// a host that does not answer costs the chat nothing and the attach goes on without a tail, as
/// `chat.scrollAnchor.get` does for the reading place. A late answer is still kept, for the next
/// chat that asks.
///
/// `late`: that same read's tail when it answers only after HOST_TAIL_READ_MS (a paused Cloud machine's chat, read
/// from cmux Cloud's own copy over the network, cmux#66354). No second read is made.
export function readHostTail(sessionId: string, late?: (tail: KeptTail) => void): Promise<KeptTail | undefined> {
  const read = startHostRead(sessionId);
  let waitedOut = false;
  if (late)
    void read
      .then((tail) => {
        if (waitedOut && tail) late(tail);
      })
      .catch(() => undefined);
  return Promise.race([
    read,
    new Promise<undefined>((resolve) =>
      setTimeout(() => {
        waitedOut = true;
        resolve(undefined);
      }, HOST_TAIL_READ_MS),
    ),
  ]);
}

/// Presentation-only restoration observes the same read without holding up an attach. A disk answer
/// past the 250 ms budget can still draw while ready is pending; leaving the page stops observing
/// without starting another read.
export function observeHostTail(sessionId: string, draw: (tail: KeptTail) => void): () => void {
  let stopped = false;
  void startHostRead(sessionId)
    .then((tail) => {
      if (!stopped && tail) draw(tail);
    })
    .catch(() => undefined);
  return () => {
    stopped = true;
  };
}

/// Keeps the tail the host handed this page with an adopt event (AgentPaneView+SessionAdopt.swift):
/// what `chat.tail.get` would answer, without the round trip, so the adopted page draws in the event's
/// own turn. A tail this page read itself is newer and kept. True when the handed one was kept.
export function keepHandedTail(sessionId: string, value: unknown): boolean {
  if (keptTails.has(sessionId)) return false;
  const tail = tailFromHost(value);
  if (!tail) return false;
  putKeptTail(sessionId, tail);
  return true;
}

function startHostRead(sessionId: string): Promise<KeptTail | undefined> {
  const already = reading.get(sessionId);
  if (already) return already;
  const read: Promise<KeptTail | undefined> = callHost<unknown>("chat.tail.get", { sessionId })
    .then((value) => {
      const envelope = value as { stale?: unknown; sessionId?: unknown; qualifiedSessionId?: unknown } | null;
      const snapshot = envelope?.stale === true;
      const named = envelope?.sessionId === sessionId || envelope?.qualifiedSessionId === sessionId;
      const copy = snapshot && named ? peerCopyTail(value, sessionId) : undefined;
      const tail = snapshot ? copy?.tail : tailFromHost(value);
      // Only if this page read nothing of its own meanwhile (its tail is newer) and this read is still the
      // chat's: `forgetTail` drops the entry, and an in-flight answer must not put it back.
      if (tail && !keptTails.has(sessionId) && reading.get(sessionId) === read) {
        putKeptTail(sessionId, tail);
      }
      return tail;
    })
    // A host without these ops, no host at all (the gallery, a test page), or a host that refuses:
    // the chat has no kept tail and opens from acpmux, as it did before. A cache never fails an open.
    .catch(() => undefined)
    .finally(() => {
      // Only this read's own entry: a later `forgetTail` plus second read must not lose theirs to a late cleanup.
      if (reading.get(sessionId) === read) reading.delete(sessionId);
    });
  reading.set(sessionId, read);
  return read;
}

/// The host via the seam the pane's other host calls use (App.tsx `callNative`): test or automation
/// actions if installed, else the app host.
function callHost<T>(method: string, params: Record<string, unknown>): Promise<T> {
  // The client also runs with no page (its own tests, tools): no window is no host, and every caller
  // treats a refusal as "no tail kept".
  // l10n-allow: nobody reads it — every caller catches and goes on without a tail.
  if (typeof window === "undefined") return Promise.reject(new Error("the agent pane has no page"));
  const direct = window.cmuxAcpmuxActions?.[method];
  if (direct) return direct(params) as Promise<T>;
  return postNative<T>(method, params);
}

/// Hands the tail to the host for the next tab, bounded in records and bytes. Never awaited; a
/// refusal just means the next tab opens cold. `ifNewer` (a hover's hand-over, ``shareReadAhead``):
/// the host keeps it only over an older tail, and a tail cut to nothing forgets nothing.
function writeHostTail(sessionId: string, tail: KeptTail, ifNewer = false): void {
  // A put-off hand-over of this chat is older than this one; the others go first, in order.
  hostTailsSoon.delete(sessionId);
  if (hostTailsSoon.size > 0) flushHostTailsSoon();
  const bounded = hostTailOf(tail);
  // Not one record fits the host's bound (a huge paste, or a queue that fills it): the host forgets its
  // copy rather than keep an older tail under a chat this page has read on.
  if (!bounded) {
    if (!ifNewer) void callHost("chat.tail", { sessionId }).catch(() => undefined);
    return;
  }
  void callHost("chat.tail", { sessionId, ...(ifNewer ? { ifNewer: true } : {}), tail: bounded }).catch(
    () => undefined,
  );
}

/// A chat's tail handed to the host inside the request that opens a pane on it (`chat.subagentPane`
/// `handOver`), as `chat.tail` does: one request, so the host holds the tail before deciding how the
/// pane opens (#36650).
export type TailHandOver = { sessionId: string; tail: KeptTail };

/// `tail` as the host keeps it, under `writeHostTail`'s bounds; undefined when no record fits.
///
/// Its `turnOpener` is the prompt of the turn its first record is in, as the page's own tail's is
/// (direct.ts `currentTail`). The byte bound starts the tail later than the page did, often in a
/// later turn, and the page's opener went along unchanged: the next document drew that older turn's
/// prompt directly above a later turn's rows, under the older prompt's row id. A reader who had
/// rested on that prompt (the top of what the page had read) then reopened "at the place", on the
/// rows of a turn several prompts later.
export function hostTailOf(tail: KeptTail): KeptTail | undefined {
  // Count the rest of the tail first: unlike `events` it has no record-count bound, and `queue`
  // holds every queued prompt's full text (a pasted log could hand over megabytes uncounted).
  const rest = { ...tail, events: [] as EventRecord[], turnOpener: undefined };
  // Each message's streamed chunks count as one record (`packStreamed`), matching the host's
  // ``KEPT_EVENTS`` bound via `keptEvents`.
  // Only the newest command catalog is current; keeping several large copies can leave the
  // byte-bounded tail with no reply.
  let commandEvents = 0;
  for (let index = tail.events.length - 1; index >= 0; index -= 1) {
    if (tail.events[index]!.kind === "available_commands_update") {
      commandEvents += 1;
      if (commandEvents > 1) break;
    }
  }
  let eventsForPack: EventRecord[];
  if (commandEvents <= 1) {
    eventsForPack = tail.events;
  } else {
    let commandsKept = false;
    const filtered: EventRecord[] = [];
    for (let index = tail.events.length - 1; index >= 0; index -= 1) {
      const event = tail.events[index]!;
      if (event.kind === "available_commands_update") {
        if (commandsKept) continue;
        commandsKept = true;
      }
      filtered.push(event);
    }
    filtered.reverse();
    eventsForPack = filtered;
  }
  const packed = packStreamed(eventsForPack);
  const room = Math.max(0, HOST_TAIL_BYTES - bytesOf(rest));
  const { events: newest, sizes, totalBytes } = newestWithinWithBytes(packed, room);
  let start = 0;
  let turnOpener = openerOf(packed, newest, tail.turnOpener);
  // The opener counts toward the bound as the records do: the oldest ones go until both fit.
  // Because `turnOpener` is defined only when `newest[start]` does not start a turn, dropping
  // `newest[start]` leaves `turnOpener` unchanged until either the tail empties or the next event
  // starts a turn itself (making `turnOpener` undefined).
  let bytes = totalBytes;
  const openerBytes = turnOpener ? bytesOf(turnOpener) : 0;
  // ends: each pass advances `start` by one record.
  while (start < newest.length && turnOpener && bytes + openerBytes > room) {
    bytes -= sizes[start]!;
    start += 1;
    if (start === newest.length || startsTurn(newest[start]!)) turnOpener = undefined;
  }
  let events = start === 0 ? newest : newest.slice(start);
  // The newest turn's own prompt is past the bound (a pasted log): its newest records go over with
  // no opener, as a tail with no prompt to name does, so the chat is not opened cold for it.
  if (events.length === 0) {
    events = newest;
    turnOpener = undefined;
  }
  if (events.length === 0) return undefined;
  return {
    ...tail,
    events,
    turnOpener,
    // Only a whole transcript is exhausted: a byte-cut tail has older events to read
    // (test/reopened-chat-history.test.ts).
    historyExhausted: tail.historyExhausted && events.length === packed.length,
  };
}

/// The prompt of the turn `kept` starts in, `kept` being the newest records of `all`: none when it
/// starts on a prompt, else the newest prompt among the records left out, else the opener `all`
/// itself started under (`before`), its first turn's.
function openerOf(
  all: readonly EventRecord[],
  kept: readonly EventRecord[],
  before: EventRecord | undefined,
): EventRecord | undefined {
  const first = kept[0];
  if (!first || startsTurn(first)) return undefined;
  for (let at = all.length - kept.length - 1; at >= 0; at -= 1) if (startsTurn(all[at]!)) return all[at];
  return before;
}

/// A value's cost to the host: its JSON length, which both bounds use.
function bytesOf(value: unknown): number {
  return JSON.stringify(value)?.length ?? 0;
}

/// Newest records of `events` whose JSON fits `maxBytes`, alongside each kept record's JSON byte
/// length and their sum; empty if even the newest does not fit.
function newestWithinWithBytes(
  events: EventRecord[],
  maxBytes: number,
): { events: EventRecord[]; sizes: number[]; totalBytes: number } {
  const kept: EventRecord[] = [];
  const sizes: number[] = [];
  let bytes = 0;
  for (let at = events.length - 1; at >= 0; at -= 1) {
    const event = events[at]!;
    const size = JSON.stringify(event).length;
    if (bytes + size > maxBytes) break;
    bytes += size;
    kept.push(event);
    sizes.push(size);
  }
  kept.reverse();
  sizes.reverse();
  return { events: kept, sizes, totalBytes: bytes };
}

/// Kinds streamed a few words per record (acpmux journals each chunk), thinking above all: 5,906
/// of one Claude chat's 8,300 records, beside 227 tool calls.
const STREAMED_KINDS = new Set(["agent_message_chunk", "agent_thought_chunk"]);

function isStreamedTextChunk(event: EventRecord): boolean {
  if (!STREAMED_KINDS.has(event.kind)) return false;
  const content = event.msg?.params?.update?.content;
  return content?.type === "text" && typeof content.text === "string";
}

function sameJsonValue(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (a === null || b === null || typeof a !== "object" || typeof b !== "object") return false;
  if (Array.isArray(a)) {
    if (!Array.isArray(b) || a.length !== b.length) return false;
    for (let i = 0; i < a.length; i += 1) {
      const av = a[i] === undefined ? null : a[i];
      const bv = b[i] === undefined ? null : b[i];
      if (!sameJsonValue(av, bv)) return false;
    }
    return true;
  }
  if (Array.isArray(b)) return false;
  return sameJsonObject(a as Record<string, unknown>, b as Record<string, unknown>);
}

function sameJsonObject(
  a: Record<string, unknown>,
  b: Record<string, unknown>,
  skip1?: string,
  skip2?: string,
  skip3?: string,
): boolean {
  if (a === b) return true;
  let countA = 0;
  for (const key in a) {
    if (!Object.prototype.hasOwnProperty.call(a, key)) continue;
    if (key === skip1 || key === skip2 || key === skip3) continue;
    const av = a[key];
    if (av === undefined) continue;
    countA += 1;
    if (!Object.prototype.hasOwnProperty.call(b, key)) return false;
    if (!sameJsonValue(av, b[key])) return false;
  }
  let countB = 0;
  for (const key in b) {
    if (!Object.prototype.hasOwnProperty.call(b, key)) continue;
    if (key === skip1 || key === skip2 || key === skip3) continue;
    if (b[key] !== undefined) countB += 1;
  }
  return countA === countB;
}

/// Whether two streamed text chunks share every field except `seq`, `at`, and `content.text`,
/// without allocating intermediate objects or invoking `JSON.stringify`.
function sameStreamedRun(a: EventRecord, b: EventRecord): boolean {
  if (a === b) return true;
  if (a.kind !== b.kind || a.dir !== b.dir || a.sessionId !== b.sessionId) return false;
  if (!sameJsonObject(a as Record<string, unknown>, b as Record<string, unknown>, "seq", "at", "msg")) return false;
  const msgA = a.msg;
  const msgB = b.msg;
  if (msgA === msgB) return true;
  if (!sameJsonObject(msgA, msgB, "params")) return false;
  const paramsA = msgA.params as Record<string, unknown>;
  const paramsB = msgB.params as Record<string, unknown>;
  if (paramsA === paramsB) return true;
  if (!sameJsonObject(paramsA, paramsB, "update")) return false;
  const updateA = paramsA.update as Record<string, unknown>;
  const updateB = paramsB.update as Record<string, unknown>;
  if (updateA === updateB) return true;
  if (!sameJsonObject(updateA, updateB, "content")) return false;
  const contentA = updateA.content as Record<string, unknown>;
  const contentB = updateB.content as Record<string, unknown>;
  return sameJsonObject(contentA, contentB, "text");
}

/// Newest records a tail keeps: the last ``KEPT_EVENTS`` messages, each run of streamed chunks
/// counted once. A run is never cut: the tail starts where one starts. Records stay unchanged;
/// only the host hand-over packs runs (`packStreamed`), keeping the host's bound at ``KEPT_EVENTS``.
export function keptEvents(events: EventRecord[]): EventRecord[] {
  let count = 0;
  let start = events.length;
  let newerEvent: EventRecord | undefined;
  for (let at = events.length - 1; at >= 0; at -= 1) {
    const event = events[at]!;
    const streamed = isStreamedTextChunk(event);
    if (!streamed || !newerEvent || !sameStreamedRun(event, newerEvent)) {
      if (count === KEPT_EVENTS) break;
      count += 1;
    }
    start = at;
    newerEvent = streamed ? event : undefined;
  }
  return events.slice(start);
}

/// One run's chunks packed: each chunk's seq, time and text length, in order.
type PackedChunk = [seq: number, at: number, length: number];
type PackedRecord = EventRecord & { chunks?: PackedChunk[] };

/// `events` with each run of one message's streamed chunks packed as one record for the host: text
/// joined, last chunk's `seq` and `at` (host keeps the tail with newest `seq`, AgentPaneTailCache
/// `newestSeq`), and `chunks` for `unpackStreamed`. Lossless.
export function packStreamed(events: EventRecord[]): EventRecord[] {
  const out: EventRecord[] = [];
  const run: EventRecord[] = [];
  const close = () => {
    const len = run.length;
    if (len === 0) return;
    if (len === 1) {
      out.push(run[0]!);
    } else {
      const first = run[0]!;
      const last = run[len - 1]!;
      const update = first.msg.params.update;
      let joined = "";
      const chunks: PackedChunk[] = [];
      for (let i = 0; i < len; i += 1) {
        const event = run[i]!;
        const chunkText = event.msg.params.update.content.text as string;
        joined += chunkText;
        chunks.push([event.seq, event.at, chunkText.length]);
      }
      const packed: PackedRecord = {
        ...first,
        seq: last.seq,
        at: last.at,
        msg: {
          ...first.msg,
          params: { ...first.msg.params, update: { ...update, content: { ...update.content, text: joined } } },
        },
        chunks,
      };
      out.push(packed);
    }
    run.length = 0;
  };
  for (let i = 0; i < events.length; i += 1) {
    const event = events[i]!;
    if (!isStreamedTextChunk(event)) {
      if (run.length > 0) close();
      out.push(event);
      continue;
    }
    if (run.length > 0 && !sameStreamedRun(event, run[0]!)) close();
    run.push(event);
  }
  close();
  return out;
}

/// Reverses `packStreamed`. A packed record whose chunks do not add up to its text is dropped; the
/// chat opens without that message until attach reads it, as with a missed live chunk.
export function unpackStreamed(events: EventRecord[]): EventRecord[] {
  const out: EventRecord[] = [];
  for (let i = 0; i < events.length; i += 1) {
    const event = events[i] as PackedRecord;
    const { chunks, ...record } = event;
    if (chunks === undefined) {
      out.push(event);
      continue;
    }
    const text = record.msg?.params?.update?.content?.text;
    if (!Array.isArray(chunks) || typeof text !== "string") continue;
    let valid = true;
    let totalLength = 0;
    for (let c = 0; c < chunks.length; c += 1) {
      const chunk = chunks[c];
      if (
        !Array.isArray(chunk) ||
        typeof chunk[0] !== "number" ||
        typeof chunk[1] !== "number" ||
        typeof chunk[2] !== "number" ||
        chunk[2] < 0
      ) {
        valid = false;
        break;
      }
      totalLength += chunk[2];
    }
    if (!valid || totalLength !== text.length) continue;
    let from = 0;
    const update = record.msg.params.update;
    for (let c = 0; c < chunks.length; c += 1) {
      const [seq, at, length] = chunks[c]!;
      out.push({
        ...record,
        seq,
        at,
        msg: {
          ...record.msg,
          params: {
            ...record.msg.params,
            update: { ...update, content: { ...update.content, text: text.slice(from, from + length) } },
          },
        },
      });
      from += length;
    }
  }
  return out;
}

/// The host's answer as a tail, or undefined if none or unrelated. Only the shape the page wrote
/// is read; anything missing opens the chat cold.
function tailFromHost(value: unknown): KeptTail | undefined {
  const tail = (value ?? undefined) as Partial<KeptTail> | undefined;
  if (!tail || typeof tail !== "object") return undefined;
  const listed = Array.isArray(tail.events) ? tail.events : [];
  const packed = listed.filter(isEventRecord);
  // Packed messages back to the page's original chunks (`packStreamed`).
  const events = unpackStreamed(packed.slice(-KEPT_EVENTS));
  if (events.length === 0) return undefined;
  return {
    events,
    summary: typeof tail.summary === "object" && tail.summary !== null ? tail.summary : undefined,
    turnOpener: isEventRecord(tail.turnOpener) ? tail.turnOpener : undefined,
    // Only a whole tail may claim history is read through: a dropped record or cap cut would hide
    // older turns (#23064).
    historyExhausted:
      tail.historyExhausted === true &&
      packed.length === listed.length &&
      packed.length <= KEPT_EVENTS &&
      events.length === packed.reduce((count, event) => count + ((event as PackedRecord).chunks?.length ?? 1), 0),
    queue: Array.isArray(tail.queue) ? (tail.queue as QueuedPrompt[]) : [],
    configSeq: typeof tail.configSeq === "number" ? tail.configSeq : 0,
    usageFromSeq: typeof tail.usageFromSeq === "number" ? tail.usageFromSeq : 0,
    ...(typeof tail.forkedThrough === "number" ? { forkedThrough: tail.forkedThrough } : {}),
  };
}

function isEventRecord(value: unknown): value is EventRecord {
  const event = value as EventRecord | undefined;
  return (
    typeof event === "object" &&
    event !== null &&
    typeof event.seq === "number" &&
    typeof event.kind === "string" &&
    typeof event.msg === "object" &&
    event.msg !== null
  );
}

/// Test seam: a fresh page with no tails (the host keeps its own).
export function resetKeptTailsForTests(): void {
  keptTails.clear();
  keptTailBytes.clear();
  keptTailTotalBytes = 0;
  readAheadTails.clear();
  readAheadTailBytes.clear();
  readAheadTailTotalBytes = 0;
  reading.clear();
  shownThrough.clear();
}
