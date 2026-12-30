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
// not read (a streaming turn's last rows again, or a newly prepended older page), all of them into
// the store in one call, and a row that names nothing (`mayName`) never reaches it. A closed turn's
// scope never changes while the reading is kept, so only the open turn's rows draw again when the
// chat names something new.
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

/** Where each turn starts in logical coordinates (`index + origin`, invariant across older-page
 *  prepends), by the id of the prompt that opened it ("" before the first), split into prepended
 *  starts (`headStarts`, strictly descending so prepending a page is O(pageTurns)) and appended
 *  starts (`tailStarts`, strictly ascending), plus the turn open at the last prefix row read. */
type Reading = {
  turns: Map<string, number>;
  headStarts: number[];
  tailStarts: number[];
  turn: string;
};

/** Kept between renders. A streaming turn changes only the transcript's last rows (a reply's text,
 *  and under it a running tool's output), so the reading of every row before them is kept
 *  (`prefix`) and only those rows are read again; each row before them costs one pointer
 *  comparison. An older page prepended above the kept rows shifts `origin` and reads only the
 *  prepended page and any leading rows before the first kept prompt. `tail` is how many rows at
 *  the end stay out of the kept reading: one, until a snapshot changes a row above the last
 *  (`MAX_TAIL` at most), since a changed row inside the kept reading reads the whole chat again,
 *  on every streamed chunk (composer-typing L1 at 6,000 rows: 3 ms of every 80). `reads` counts
 *  the rows read into a reading, for the test that holds this. `rowTurn` is each row's turn by
 *  its id. The scopes drawn last are kept too, so a transcript that names nothing new keeps every
 *  row's scope object (a new one re-renders the row). */
export type ReferenceScopeCache = {
  source?: readonly object[];
  prefix?: Reading;
  prefixLength: number;
  /** Logical coordinate of `source[0]`: starts at 0 and decreases by `by` on each older-page
   *  prepend so every kept row keeps its logical coordinate without touching `turns` or `starts`. */
  origin: number;
  /** Sparse `[logicalCoord, text]` prefix entries that passed `mayName`, kept in ascending
   *  logical order so an older-page prepend can re-sync WASM evidence without re-scanning rows. */
  observed?: [number, string][];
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
  cache.origin = 0;
  cache.observed = undefined;
}

/** The most rows at the transcript's end kept out of the kept reading. */
const MAX_TAIL = 8;

export const newReferenceScopeCache = (): ReferenceScopeCache => ({
  prefixLength: 0,
  origin: 0,
  generation: 0,
  tail: 1,
  reads: 0,
  rowTurn: new Map(),
  scopes: new Map(),
});

const empty = (): Reading => ({ turns: new Map(), headStarts: [], tailStarts: [], turn: "" });

type Row = Pick<AcpmuxRow, "id" | "kind" | "text" | "items">;

/** What a row shows that the chat's known references read: a prompt or reply's text, a command
 *  that succeeded and its output (a failed `gh pr view 12 -R o/r` is no evidence). */
function rowTexts(row: Row, at: number, into: [number, string][], onlyNamed = false): void {
  if ((row.kind === "user" || row.kind === "assistant") && row.text) {
    if (!onlyNamed || mayName(row.text)) into.push([at, row.text]);
  } else if (row.kind === "activity")
    for (const { tool } of row.items ?? [])
      if (tool && tool.status === "completed" && (tool.exitCode ?? 0) === 0) {
        if (tool.command && (!onlyNamed || mayName(tool.command))) into.push([at, tool.command]);
        if (tool.output && (!onlyNamed || mayName(tool.output))) into.push([at, tool.output]);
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

function readPrefixRow(
  reading: Reading,
  row: Row,
  index: number,
  logical: number,
  texts: [number, string][] | undefined,
  observed: [number, string][] | undefined,
) {
  if (texts) {
    const before = texts.length;
    rowTexts(row, index, texts, true);
    if (observed) for (let i = before; i < texts.length; i++) observed.push([logical, texts[i]![1]]);
  }
  if (row.kind === "user") {
    reading.turn = row.id;
    reading.turns.set(row.id, logical);
    reading.tailStarts.push(logical);
  }
}

/** The scope of each turn, by the id of the prompt that opened it. `source` is the client's rows,
 *  which still hold the work a closed "Worked for" folds away and the prompts it hides
 *  (conversation/turns.ts). A turn starts at each prompt (an agent's message is one). */
export function referenceScopes(
  source: readonly Row[],
  cache: ReferenceScopeCache = newReferenceScopeCache(),
): (opener: string) => ReferenceScope {
  const prevSource = cache.source;
  const prevPrefixLen = cache.prefixLength;
  const prevReading = cache.prefix;
  // The kept reading stands when every row it read is still the same object at the same place
  // and still fits before the volatile tail window.
  let kept = Boolean(
    prevReading && prevSource && source.length > prevPrefixLen && source.length - cache.tail >= prevPrefixLen,
  );
  let mismatchFromEnd = 0;
  if (kept) {
    const start = keptPrefix(prevSource!, source);
    for (let index = start; index < prevPrefixLen; index++) {
      if (source[index] === prevSource![index]) continue;
      kept = false;
      mismatchFromEnd = source.length - index;
      break;
    }
  }
  // An older page prepended above the kept prefix: every kept prefix row is the same object `by`
  // slots further down. Shift `origin` by `-by` and read only the prepended page (O(page)).
  let prepended = false;
  let prependBy = 0;
  if (!kept && prevReading && prevSource && prevPrefixLen > 0 && source.length > prevSource.length) {
    const by = source.length - prevSource.length;
    if (source[by] === prevSource[0]) {
      prepended = true;
      for (let index = 1; index < prevPrefixLen; index++) {
        if (source[index + by] !== prevSource[index]) {
          prepended = false;
          break;
        }
      }
      if (prepended) prependBy = by;
    }
  }

  const chat = cache.chat;
  // Every text read this snapshot, into the store in one call below.
  const texts: [number, string][] | undefined = chat === undefined ? undefined : [];
  let reading: Reading;

  if (kept) {
    reading = prevReading!;
  } else if (prepended) {
    reading = prevReading!;
    const newOrigin = cache.origin - prependBy;
    cache.origin = newOrigin;
    const pageStarts: number[] = [];
    const pageObserved: [number, string][] | undefined = chat === undefined ? undefined : [];
    let pageTurn = "";
    for (let index = 0; index < prependBy; index++) {
      const row = source[index]!;
      const logical = index + newOrigin;
      if (pageObserved) rowTexts(row, logical, pageObserved, true);
      if (row.kind === "user") {
        pageTurn = row.id;
        pageStarts.push(logical);
      }
      cache.rowTurn.set(row.id, pageTurn);
    }
    // Walk backwards so later rows in the prepended page win over earlier ones, while existing
    // turns in the kept suffix (all strictly later) still win over the prepended page.
    for (let index = prependBy - 1; index >= 0; index--) {
      const row = source[index]!;
      if (row.kind === "user" && !reading.turns.has(row.id)) reading.turns.set(row.id, index + newOrigin);
    }
    // `headStarts` stays strictly descending across arbitrary consecutive prepends.
    for (let index = pageStarts.length - 1; index >= 0; index--) reading.headStarts.push(pageStarts[index]!);
    // Any leading non-user rows of the previous prefix now belong to the prepended page's last turn.
    if (pageTurn !== "") {
      for (let index = prependBy; index < source.length; index++) {
        const row = source[index]!;
        if (row.kind === "user") break;
        cache.rowTurn.set(row.id, pageTurn);
      }
      if (reading.turn === "") reading.turn = pageTurn;
    }
    cache.reads += prependBy;
    cache.prefixLength = prevPrefixLen + prependBy;
    cache.scopes.clear();
    if (chat !== undefined) {
      const prevObserved = cache.observed ?? [];
      const merged = pageObserved!.length > 0 ? [...pageObserved!, ...prevObserved] : prevObserved;
      cache.observed = merged;
      // Always reset the chat's store entries on prepend, even when both prefix observation lists
      // are empty: volatile-tail rows observed on the previous snapshot sit at old unshifted
      // indices in githubRefsStore and will be re-observed at their shifted indices below.
      forgetChat(chat);
      cache.generation += 1;
      for (let i = 0; i < merged.length; i++) {
        const entry = merged[i]!;
        texts!.push([entry[0] - newOrigin, entry[1]]);
      }
    }
  } else {
    // A row changed near the end (not an older-page prepend) is one a streaming turn changes with
    // the last: from here on the kept reading ends above it.
    if (mismatchFromEnd > 0 && mismatchFromEnd <= MAX_TAIL) cache.tail = Math.max(cache.tail, mismatchFromEnd);
    cache.generation += 1;
    cache.rowTurn.clear();
    cache.scopes.clear();
    cache.origin = 0;
    cache.prefixLength = 0;
    cache.observed = chat === undefined ? undefined : [];
    // Its rows are read again from the first, so the chat's known references are too.
    if (chat !== undefined) forgetChat(chat);
    reading = empty();
  }

  const origin = cache.origin;
  const observed = chat === undefined ? undefined : (cache.observed ?? (cache.observed = []));
  const last = source.length - 1;
  // Where the kept reading ends: above the rows a streaming turn changes.
  const end = Math.max(0, source.length - cache.tail);
  for (let index = cache.prefixLength; index < end; index++) {
    const row = source[index]!;
    readPrefixRow(reading, row, index, index + origin, texts, observed);
    cache.reads += 1;
    cache.rowTurn.set(row.id, reading.turn);
  }
  cache.source = source;
  cache.prefix = reading;
  cache.prefixLength = end;

  // Read the volatile tail (`end .. last`, at most MAX_TAIL rows) using a tiny overlay instead of
  // cloning `reading.turns` (O(turns) Map) and `reading.starts` (O(turns) Array) whenever a user
  // prompt sits in the tail.
  let readsAny = false;
  let hasTailUser = false;
  for (let index = end; index <= last; index++) {
    const row = source[index]!;
    if (row.kind === "user") {
      readsAny = true;
      hasTailUser = true;
      break;
    }
    if (!readsAny && rowMayName(row)) readsAny = true;
  }
  let tailTurn = reading.turn;
  let tailTurnIds: string[] | undefined;
  let tailTurnCoords: number[] | undefined;
  let tailOverlayStarts: number[] | undefined;
  for (let index = end; index <= last; index++) {
    const row = source[index]!;
    if (readsAny) {
      if (texts) rowTexts(row, index, texts, true);
      if (hasTailUser && row.kind === "user") {
        const logical = index + origin;
        tailTurn = row.id;
        (tailTurnIds ??= []).push(row.id);
        (tailTurnCoords ??= []).push(logical);
        (tailOverlayStarts ??= []).push(logical);
      }
      cache.reads += 1;
    }
    cache.rowTurn.set(row.id, tailTurn);
  }

  const version = chat === undefined ? 0 : texts!.length ? observeTexts(chat, texts!) : chatVersion(chat);
  const evidenceKey = `${chat ?? ""}:${cache.generation}:${version}`;
  if (cache.evidence?.key !== evidenceKey)
    cache.evidence = { key: evidenceKey, value: { chat, generation: cache.generation, version } };
  const evidence = cache.evidence.value;

  const { turns, headStarts, tailStarts } = reading;
  // A turn ends above the next one's start (found by halving: O(log turns) a row).
  const endOf = (logicalAt: number): number => {
    const headLen = headStarts.length;
    if (headLen > 0 && logicalAt < headStarts[0]!) {
      let low = 0;
      let high = headLen;
      while (low < high) {
        const middle = (low + high) >>> 1;
        if (headStarts[middle]! > logicalAt) low = middle + 1;
        else high = middle;
      }
      return headStarts[low - 1]! - 1;
    }
    let low = 0;
    let high = tailStarts.length;
    while (low < high) {
      const middle = (low + high) >>> 1;
      if (tailStarts[middle]! > logicalAt) high = middle;
      else low = middle + 1;
    }
    if (low < tailStarts.length) return tailStarts[low]! - 1;
    if (tailOverlayStarts)
      for (let i = 0; i < tailOverlayStarts.length; i++)
        if (tailOverlayStarts[i]! > logicalAt) return tailOverlayStarts[i]! - 1;
    return OPEN;
  };

  return (opener) => {
    let logicalAt: number | undefined;
    if (tailTurnIds) {
      for (let i = tailTurnIds.length - 1; i >= 0; i--)
        if (tailTurnIds[i] === opener) {
          logicalAt = tailTurnCoords![i]!;
          break;
        }
    }
    if (logicalAt === undefined) logicalAt = turns.get(opener) ?? origin;
    const logicalEnd = endOf(logicalAt);
    const at = logicalAt - origin;
    const turnEnd = logicalEnd === OPEN ? OPEN : logicalEnd - origin;
    const key =
      turnEnd === OPEN ? `${cache.generation}:${at}:${OPEN}:${version}` : `${cache.generation}:${at}:${turnEnd}`;
    const scope = cache.scopes.get(opener);
    if (scope) cache.scopes.delete(opener);
    if (scope?.key === key) {
      cache.scopes.set(opener, scope);
      return scope.scope;
    }
    const next = { evidence, at, end: turnEnd };
    if (cache.scopes.size >= MAX_KEPT_TURNS) cache.scopes.delete(cache.scopes.keys().next().value!);
    cache.scopes.set(opener, { key, scope: next });
    return next;
  };
}

/** The id of the prompt that opened the turn drawn row `rows[index]` is in: its own row's (an
 *  edit card drawn again under "Worked for" is `<id>:fold`), else that of the nearest row above
 *  it that came from the client (a "Worked for" line, a date or a footer is the pane's own). */
export function turnOpener(cache: ReferenceScopeCache, rows: readonly Pick<AcpmuxRow, "id">[], index: number): string {
  for (let at = index; at >= 0; at--) {
    const id = rows[at]!.id;
    const turn = cache.rowTurn.get(id.endsWith(":fold") ? id.slice(0, -5) : id);
    if (turn !== undefined) return turn;
  }
  return "";
}

/** Turns of chats this view drew before, kept no longer than this. */
const MAX_KEPT_TURNS = 4_000;
