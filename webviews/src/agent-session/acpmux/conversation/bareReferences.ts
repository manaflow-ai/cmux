// Which repository a bare `#N` in the transcript means (Leo 2026-10-22: "in a nother chat it kept
// only linking to [the folder's repository] and not the cmux repo"; 2026-12-09: "this was
// erroneously marked hq instead of infra", "like this became cmux instead of cmuxterm-hq for some
// reason"). This file reads each row (a prompt, a reply, a completed command and its output) into
// the chat's evidence in the Rust store (githubRefsStore.ts, cmux-tui crate cmux-github-refs) and
// gives each turn its scope; the store decides, never guessing:
//
// 1. `owner/repo#N`, `name#N` and a GitHub address name their own repository; a bare `#N` after
//    one in the same sentence or list is that repository's (`cmux-infra #3580 and #3095`).
// 2. Else the repository this chat named N with last, up to the end of the reply's turn (a later
//    turn never changes an earlier turn's link).
// 3. Else the folder's repository, only while the chat named no other repository, and only for a
//    number as long as the folder's numbers the chat named (Leo 2026-10-29, "#1 / #2").
// 4. Else text: never another chat's numbers, and never "a repository that has a pull request N".
//
// Cost (Leo: "while making sure it's performance, of course"): a snapshot reads only rows it has
// not read (a streaming turn's last rows again), all of them into the store in one call, and a row
// that names nothing (`mayName`) never reaches it. A closed turn's scope never changes while the
// reading is kept, so only the open turn's rows draw again when the chat names something new.
import { createContext } from "react";
import { chatVersion, forgetChat, mayName, observeTexts, setChatFolder } from "../../../githubRefsStore";
import type { AcpmuxRow } from "../model";
import { keptPrefix } from "./prefixFlatMap";

/** What the whole transcript says, shared by every row: the chat whose known references
 *  (githubRefsStore.ts) a bare `#N` resolves against, its reading (a new one when a row far above
 *  the end changed) and how many times what it named changed. */
export type ReferenceEvidence = { chat?: string; generation: number; version: number };

/** A turn's evidence, and where it starts and ends (its last row; `OPEN` for the last turn). */
export type ReferenceScope = { evidence: ReferenceEvidence; at: number; end: number };

/** The row a chip draws in (App.tsx VirtualTranscript); null outside a transcript. */
export const ReferenceScopeContext = createContext<ReferenceScope | null>(null);

/** The last turn's end: it grows with the chat. */
export const OPEN = Number.MAX_SAFE_INTEGER;

/** Where each turn starts, by the id of the prompt that opened it ("" before the first), the
 *  starts in order, and the turn open at the last row read. A copy shares nothing it changes. */
type Reading = { turns: Map<string, number>; starts: number[]; turn: string };

/** Kept between renders. A streaming turn changes only the transcript's last rows (a reply's text,
 *  and under it a running tool's output), so the reading of every row before them is kept
 *  (`prefix`) and only those rows are read again; each row before them costs one pointer
 *  comparison. `tail` is how many rows at the end stay out of the kept reading: one, until a
 *  snapshot changes a row above the last (`MAX_TAIL` at most), since a changed row inside the kept
 *  reading reads the whole chat again, on every streamed chunk (composer-typing L1 at 6,000 rows:
 *  3 ms of every 80). `reads` counts the rows read into a reading, for the test that holds this.
 *  `rowTurn` is each row's turn by its id. The scopes drawn last are kept too, so a transcript
 *  that names nothing new keeps every row's scope object (a new one re-renders the row). */
export type ReferenceScopeCache = {
  source?: readonly object[];
  prefix?: Reading;
  prefixLength: number;
  generation: number;
  tail: number;
  reads: number;
  rowTurn: Map<string, string>;
  evidence?: { key: string; value: ReferenceEvidence };
  scopes: Map<string, { key: string; scope: ReferenceScope }>;
  /** The chat its rows are read into (githubRefsStore.ts), and its folder's remote. */
  chat?: string;
  folder?: string;
};

/** The chat `cache` reads its rows into, and its folder's remote; another chat or folder reads
 *  it again (every turn's links may change). */
export function setReferenceChat(cache: ReferenceScopeCache, chat: string | undefined, folder: string | undefined) {
  if (cache.chat === chat && cache.folder === folder) return;
  if (chat !== undefined) setChatFolder(chat, folder);
  cache.chat = chat;
  cache.folder = folder;
  cache.source = undefined;
  cache.prefix = undefined;
  cache.prefixLength = 0;
}

/** The most rows at the transcript's end kept out of the kept reading. */
const MAX_TAIL = 8;

export const newReferenceScopeCache = (): ReferenceScopeCache => ({
  prefixLength: 0,
  generation: 0,
  tail: 1,
  reads: 0,
  rowTurn: new Map(),
  scopes: new Map(),
});

const empty = (): Reading => ({ turns: new Map(), starts: [], turn: "" });
const copy = (reading: Reading): Reading => ({
  turns: new Map(reading.turns),
  starts: reading.starts.slice(),
  turn: reading.turn,
});

type Row = Pick<AcpmuxRow, "id" | "kind" | "text" | "items">;

/** What a row shows that the chat's known references read: a prompt or reply's text, a command
 *  that succeeded and its output (a failed `gh pr view 12 -R o/r` is no evidence). */
function rowTexts(row: Row, at: number, into: [number, string][]): void {
  if ((row.kind === "user" || row.kind === "assistant") && row.text) into.push([at, row.text]);
  else if (row.kind === "activity")
    for (const { tool } of row.items ?? [])
      if (tool && tool.status === "completed" && (tool.exitCode ?? 0) === 0) {
        if (tool.command) into.push([at, tool.command]);
        if (tool.output) into.push([at, tool.output]);
      }
}

/** Whether reading `row`'s texts may name a repository (without mutating turn bounds). */
function rowMayName(row: Row): boolean {
  if (row.kind === "assistant") return Boolean(row.text && mayName(row.text));
  if (row.kind === "activity")
    for (const { tool } of row.items ?? [])
      if (tool && tool.status === "completed" && (tool.exitCode ?? 0) === 0)
        if ((tool.command && mayName(tool.command)) || (tool.output && mayName(tool.output))) return true;
  return false;
}

function read(reading: Reading, row: Row, at: number, texts: [number, string][] | undefined) {
  if (texts) rowTexts(row, at, texts);
  if (row.kind === "user") {
    reading.turn = row.id;
    reading.turns.set(row.id, at);
    reading.starts.push(at);
  }
}

/** The scope of each turn, by the id of the prompt that opened it. `source` is the client's rows,
 *  which still hold the work a closed "Worked for" folds away and the prompts it hides
 *  (conversation/turns.ts). A turn starts at each prompt (an agent's message is one). */
export function referenceScopes(
  source: readonly Row[],
  cache: ReferenceScopeCache = newReferenceScopeCache(),
): (opener: string) => ReferenceScope {
  // The kept reading stands when every row it read is still the same object at the same place.
  let kept = Boolean(cache.prefix && cache.source && source.length > cache.prefixLength);
  if (kept) {
    const start = keptPrefix(cache.source!, source);
    for (let index = start; index < cache.prefixLength; index++) {
      if (source[index] === cache.source![index]) continue;
      kept = false;
      // A row changed this near the end is one a streaming turn changes with the last: from here on
      // the kept reading ends above it.
      const fromEnd = source.length - index;
      if (fromEnd <= MAX_TAIL) cache.tail = Math.max(cache.tail, fromEnd);
      break;
    }
  }
  const chat = cache.chat;
  if (!kept) {
    cache.generation += 1;
    cache.rowTurn.clear();
    cache.scopes.clear();
    // Its rows are read again from the first, so the chat's known references are too.
    if (chat !== undefined) forgetChat(chat);
  }
  // Every text read this snapshot, into the store in one call below.
  const texts: [number, string][] | undefined = chat === undefined ? undefined : [];
  const last = source.length - 1;
  // Where the kept reading ends: above the rows a streaming turn changes.
  const end = Math.max(0, source.length - cache.tail);
  // The kept reading is only read from when no row before its end is new: copied only when the
  // loop below reads more into it (a copy is O(turns), once per snapshot).
  const reading = kept ? (cache.prefixLength < end ? copy(cache.prefix!) : cache.prefix!) : empty();
  for (let index = kept ? cache.prefixLength : 0; index < end; index++) {
    read(reading, source[index]!, index, texts);
    cache.reads += 1;
    cache.rowTurn.set(source[index]!.id, reading.turn);
  }
  cache.source = source;
  cache.prefix = reading;
  cache.prefixLength = end;
  // The rows after it are read over a copy only when one opens a turn (mutating `reading.turns`
  // and `reading.starts`). A streaming reply or tool output naming a PR/repo only feeds `texts`,
  // avoiding an O(turns) Map + Array copy on every streamed chunk.
  let readsAny = false;
  let mutatesReading = false;
  for (let index = end; index <= last; index++) {
    const row = source[index]!;
    if (row.kind === "user") {
      readsAny = true;
      mutatesReading = true;
      break;
    }
    if (!readsAny && rowMayName(row)) readsAny = true;
  }
  const whole = mutatesReading ? copy(reading) : reading;
  for (let index = end; index <= last; index++) {
    if (readsAny) {
      read(whole, source[index]!, index, texts);
      cache.reads += 1;
    }
    cache.rowTurn.set(source[index]!.id, whole.turn);
  }
  const version = chat === undefined ? 0 : texts!.length ? observeTexts(chat, texts!) : chatVersion(chat);
  const evidenceKey = `${chat ?? ""}:${cache.generation}:${version}`;
  if (cache.evidence?.key !== evidenceKey)
    cache.evidence = { key: evidenceKey, value: { chat, generation: cache.generation, version } };
  const evidence = cache.evidence.value;
  if (cache.scopes.size > MAX_KEPT_TURNS) cache.scopes.clear();
  const starts = whole.starts;
  // A turn ends above the next one's start (found by halving: O(log turns) a row).
  const endOf = (at: number) => {
    let low = 0;
    let high = starts.length;
    while (low < high) {
      const middle = (low + high) >>> 1;
      if (starts[middle]! > at) high = middle;
      else low = middle + 1;
    }
    return low < starts.length ? starts[low]! - 1 : OPEN;
  };
  return (opener) => {
    const at = whole.turns.get(opener) ?? 0;
    const turnEnd = endOf(at);
    // A closed turn's links change only with a new reading (the generation clears these); the open
    // one's with anything the chat names.
    const key =
      turnEnd === OPEN ? `${cache.generation}:${at}:${OPEN}:${version}` : `${cache.generation}:${at}:${turnEnd}`;
    const scope = cache.scopes.get(opener);
    if (scope?.key === key) return scope.scope;
    const next = { evidence, at, end: turnEnd };
    cache.scopes.set(opener, { key, scope: next });
    return next;
  };
}

/** The id of the prompt that opened the turn drawn row `rows[index]` is in: its own row's (an
 *  edit card drawn again under "Worked for" is `<id>:fold`), else that of the nearest row above
 *  it that came from the client (a "Worked for" line, a date or a footer is the pane's own). */
export function turnOpener(cache: ReferenceScopeCache, rows: readonly Pick<AcpmuxRow, "id">[], index: number): string {
  for (let at = index; at >= 0; at--) {
    const turn = cache.rowTurn.get(rows[at]!.id.replace(/:fold$/, ""));
    if (turn !== undefined) return turn;
  }
  return "";
}

/** Turns of chats this view drew before, kept no longer than this. */
const MAX_KEPT_TURNS = 4_000;
