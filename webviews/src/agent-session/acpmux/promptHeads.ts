import { sentByPerson, type AcpmuxRow } from "./model";

/// One prompt as the index names it.
/// `others`: the person did not type it (acpmux's `others`, hub/paging.rs `prompt_index_msg`).
/// `reply`: the start of the turn's reply (its first assistant text), when the index or the held rows had it: the scroll
/// rail's card previews it for a turn outside the held window (RFD 0199 §1), cut to `REPLY_HEAD_CHARS`.
export type PromptHead = { seq: number; at: number; text: string; promptId?: string; others?: true; reply?: string };

/// What of a turn's reply a head keeps: past what the card's preview reads (threadMinimap/model.ts `PREVIEW`, 480
/// chars of spans) with room for the markdown it drops.
export const REPLY_HEAD_CHARS = 600;

/// Operation counts the bound tests read (webviews/test/prompt-heads-bounds.test.ts): `idScans` counts prompts a
/// promptId lookup stepped over, `mergedHeads` the heads a `merged` copied.
export const promptHeadsStats = { idScans: 0, mergedHeads: 0 };

/// A chat's prompt index (`_acpmux/events` `promptIndex`): each prompt older than the held rows, by seq, oldest first,
/// with its time, the start of its text and its promptId. It is held as columns, never as an object a prompt: a
/// 100k-row chat's 50k prompts were a row, a turn, a tick and a key map entry each in the rail, about 15 MB of the
/// renderer's heap a chat (bench/chat-100k-flat.bench.ts). Readers ask for one prompt at a time (railRows.ts names
/// only the rows it draws or looks up).
///
/// Plain data, read through the `PromptHeads` functions: a snapshot is copied with `structuredClone` on its way to a
/// gallery's pane, and a copy keeps typed arrays and strings but no class's methods.
export type PromptHeads = {
  /// The prompts this view holds: a prefix of the columns (`PromptHeads.before`).
  readonly length: number;
  readonly seqs: Float64Array;
  readonly ats: Float64Array;
  /// Every prompt's text joined, and where each starts (one more than `seqs`: the last is the end).
  readonly texts: string;
  readonly textStarts: Uint32Array;
  /// The promptIds the same way, when any prompt has one. A promptId an earlier prompt already has is left out (an
  /// empty string), so every prompt's key is its own (railRows.ts `indexedTurn`; model.ts `ticksOf` did the same).
  readonly promptIds?: string;
  readonly promptIdStarts?: Uint32Array;
  /// 1 for each prompt the person did not type (`PromptHead.others`), when any is.
  readonly others?: Uint8Array;
  /// Each prompt's reply head (`PromptHead.reply`) the same way, when any prompt has one; an empty one is none.
  readonly replies?: string;
  readonly replyStarts?: Uint32Array;
  /// Logical prompt count when an older prefix is represented by count-only rail rows. `length`
  /// remains the number of heads whose columns are retained.
  readonly totalLength?: number;
  readonly omittedOthers?: number;
  /// Compact identity columns for a count-only prefix. Text and reply payloads are intentionally
  /// absent, so a bounded tail keeps keys for old rail rows without retaining their prompt bodies.
  readonly omitted?: PromptHeads;
};

const logicalLength = (heads: PromptHeads): number => heads.totalLength ?? heads.length;

function withPrefix(heads: PromptHeads, omitted: number, omittedOthers = 0, omittedHeads?: PromptHeads): PromptHeads {
  return omitted > 0
    ? {
        ...heads,
        totalLength: heads.length + omitted,
        omittedOthers,
        ...((omittedHeads ?? heads.omitted) ? { omitted: omittedHeads ?? heads.omitted } : {}),
      }
    : heads;
}

function metadata(heads: PromptHeads): PromptHeads {
  return {
    ...heads,
    texts: "",
    textStarts: new Uint32Array(heads.length + 1),
    replies: undefined,
    replyStarts: undefined,
    totalLength: undefined,
    omittedOthers: undefined,
    omitted: undefined,
  };
}

function unknownMetadata(length: number): PromptHeads {
  return {
    length,
    seqs: new Float64Array(length).fill(Number.NaN),
    ats: new Float64Array(length),
    texts: "",
    textStarts: new Uint32Array(length + 1),
  };
}

function appendMetadata(left: PromptHeads, right: PromptHeads): PromptHeads {
  if (!left.length) return right;
  if (!right.length) return left;
  const length = left.length + right.length;
  const seqs = new Float64Array(length);
  const ats = new Float64Array(length);
  seqs.set(left.seqs);
  seqs.set(right.seqs, left.length);
  ats.set(left.ats);
  ats.set(right.ats, left.length);
  const ids = new Array<string>(length).fill("");
  const seen = new Set<string>();
  for (let index = 0; index < left.length; index += 1) {
    const id = promptId(left, index);
    if (id && !seen.has(id)) {
      ids[index] = id;
      seen.add(id);
    }
  }
  for (let index = 0; index < right.length; index += 1) {
    const id = promptId(right, index);
    if (id && !seen.has(id)) {
      ids[left.length + index] = id;
      seen.add(id);
    }
  }
  const promptIds = joined(ids);
  const hasIds = ids.some(Boolean);
  const others = left.others || right.others ? new Uint8Array(length) : undefined;
  if (others) {
    if (left.others) others.set(left.others);
    if (right.others) others.set(right.others, left.length);
  }
  return {
    length,
    seqs,
    ats,
    texts: "",
    textStarts: new Uint32Array(length + 1),
    ...(hasIds ? { promptIds: promptIds.text, promptIdStarts: promptIds.starts } : {}),
    ...(others ? { others } : {}),
  };
}

function metadataPrefix(heads: PromptHeads, end: number): PromptHeads {
  const prefix = end > 0 ? metadata(spliced(heads, 0, end, new Map(), [])) : PromptHeads.EMPTY;
  const priorCount = logicalLength(heads) - heads.length;
  const prior = heads.omitted ?? PromptHeads.EMPTY;
  const unknown = Math.max(0, priorCount - prior.length);
  return appendMetadata(appendMetadata(unknownMetadata(unknown), prior), prefix);
}

function countOthers(heads: PromptHeads): number {
  let count = 0;
  if (heads.others) for (const value of heads.others) count += value;
  return count;
}

function metadataOthers(heads: PromptHeads): number {
  return countOthers(heads);
}

function personMetadata(heads: PromptHeads): PromptHeads {
  const omittedCount = logicalLength(heads) - heads.length;
  if (omittedCount <= 0) return PromptHeads.EMPTY;
  const omitted = heads.omitted ?? PromptHeads.EMPTY;
  const unknownCount = Math.max(0, omittedCount - omitted.length);
  const knownOthers = metadataOthers(omitted);
  const unknownOthers = Math.max(0, Math.min(unknownCount, (heads.omittedOthers ?? knownOthers) - knownOthers));
  const unknownPeople = unknownCount - unknownOthers;
  const people: PromptHead[] = [];
  for (let index = 0; index < omitted.length; index += 1)
    if (Number.isFinite(omitted.seqs[index]) && !isOthers(omitted, index))
      people.push(PromptHeads.head(omitted, index));
  return appendMetadata(unknownMetadata(unknownPeople), metadata(of(people)));
}

function joined(values: readonly string[]): { text: string; starts: Uint32Array } {
  const starts = new Uint32Array(values.length + 1);
  let at = 0;
  for (let index = 0; index < values.length; index += 1) {
    starts[index] = at;
    at += values[index]!.length;
  }
  starts[values.length] = at;
  return { text: values.join(""), starts };
}

function of(heads: readonly PromptHead[]): PromptHeads {
  const seqs = new Float64Array(heads.length);
  const ats = new Float64Array(heads.length);
  heads.forEach((head, index) => {
    seqs[index] = head.seq;
    ats[index] = head.at;
  });
  const texts = joined(heads.map((head) => head.text));
  const seen = new Set<string>();
  const ids = heads.map((head) => {
    const id = head.promptId ?? "";
    if (!id || seen.has(id)) return "";
    seen.add(id);
    return id;
  });
  const promptIds = seen.size ? joined(ids) : undefined;
  const others = heads.some((head) => head.others)
    ? Uint8Array.from(heads, (head) => (head.others ? 1 : 0))
    : undefined;
  const replies = heads.some((head) => head.reply)
    ? joined(heads.map((head) => (head.reply ?? "").slice(0, REPLY_HEAD_CHARS)))
    : undefined;
  return {
    length: heads.length,
    seqs,
    ats,
    texts: texts.text,
    textStarts: texts.starts,
    ...(promptIds ? { promptIds: promptIds.text, promptIdStarts: promptIds.starts } : {}),
    ...(others ? { others } : {}),
    ...(replies ? { replies: replies.text, replyStarts: replies.starts } : {}),
  };
}

const isOthers = (heads: PromptHeads, index: number): boolean => heads.others?.[index] === 1;

/// One joined column of `heads`' prompts [start, end), with `fills` (index → value, ascending, each where the column
/// was empty) put in and `tail` after: integer and string work only, no head object a prompt (`merged`).
function splicedColumn(
  text: string | undefined,
  starts: Uint32Array | undefined,
  start: number,
  end: number,
  fills: readonly (readonly [number, string])[],
  tail: readonly string[],
): { text: string; starts: Uint32Array } {
  const kept = end - start;
  const out = new Uint32Array(kept + tail.length + 1);
  const from = starts ? starts[start]! : 0;
  const base = text ?? "";
  let delta = 0;
  let next = 0;
  const pieces: string[] = [];
  let cursor = from;
  for (let index = start; index < end; index += 1) {
    const at = starts ? starts[index]! : 0;
    out[index - start] = at - from + delta;
    const fill = fills[next];
    if (fill && fill[0] === index) {
      pieces.push(base.slice(cursor, at), fill[1]);
      cursor = at;
      delta += fill[1].length;
      next += 1;
    }
  }
  const to = starts ? starts[end]! : 0;
  pieces.push(base.slice(cursor, to));
  let at = to - from + delta;
  out[kept] = at;
  for (let index = 0; index < tail.length; index += 1) {
    at += tail[index]!.length;
    out[kept + index + 1] = at;
  }
  pieces.push(...tail);
  return { text: pieces.join(""), starts: out };
}

/// `heads`' prompts [start, end) with `fills`' replies and `tail` (seq ascending, every one newer than the last
/// kept) after, as columns copied and spliced: O(kept) typed-array and integer work, a head object only for `tail`.
function spliced(
  heads: PromptHeads,
  start: number,
  end: number,
  fills: ReadonlyMap<number, string>,
  tail: readonly PromptHead[],
): PromptHeads {
  const kept = end - start;
  const length = kept + tail.length;
  const seqs = new Float64Array(length);
  const ats = new Float64Array(length);
  seqs.set(heads.seqs.subarray(start, end));
  ats.set(heads.ats.subarray(start, end));
  tail.forEach((head, index) => {
    seqs[kept + index] = head.seq;
    ats[kept + index] = head.at;
  });
  const texts = splicedColumn(
    heads.texts,
    heads.textStarts,
    start,
    end,
    [],
    tail.map((head) => head.text),
  );
  // A tail promptId a kept prompt or an earlier tail one has is left out, as `of` does.
  const hasIds = heads.promptIds !== undefined && heads.promptIdStarts !== undefined;
  const idMap = hasIds ? idMapOf(heads.promptIds!, heads.promptIdStarts!, heads.promptIdStarts!.length - 1) : undefined;
  const seen = new Set<string>();
  const tailIds = tail.map((head) => {
    const id = head.promptId ?? "";
    if (!id || seen.has(id)) return "";
    const at = idMap?.get(id);
    if (at !== undefined && at >= start && at < end) return "";
    seen.add(id);
    return id;
  });
  let anyKeptId = false;
  if (hasIds) {
    const starts = heads.promptIdStarts!;
    anyKeptId = starts[end]! > starts[start]!;
  }
  const promptIds =
    anyKeptId || seen.size ? splicedColumn(heads.promptIds, heads.promptIdStarts, start, end, [], tailIds) : undefined;
  const keptOthers = heads.others ? heads.others.subarray(start, end) : undefined;
  let others: Uint8Array | undefined;
  if ((keptOthers && keptOthers.includes(1)) || tail.some((head) => head.others)) {
    others = new Uint8Array(length);
    if (keptOthers) others.set(keptOthers);
    tail.forEach((head, index) => {
      if (head.others) others![kept + index] = 1;
    });
  }
  const fillList = [...fills].map(([index, value]) => [index, value.slice(0, REPLY_HEAD_CHARS)] as const);
  fillList.sort((a, b) => a[0] - b[0]);
  const tailReplies = tail.map((head) => (head.reply ?? "").slice(0, REPLY_HEAD_CHARS));
  const anyKeptReply = heads.replyStarts ? heads.replyStarts[end]! > heads.replyStarts[start]! : false;
  const replies =
    anyKeptReply || fillList.some(([, value]) => value) || tailReplies.some(Boolean)
      ? splicedColumn(heads.replies, heads.replyStarts, start, end, fillList, tailReplies)
      : undefined;
  promptHeadsStats.mergedHeads += tail.length;
  return {
    length,
    seqs,
    ats,
    texts: texts.text,
    textStarts: texts.starts,
    ...(promptIds ? { promptIds: promptIds.text, promptIdStarts: promptIds.starts } : {}),
    ...(others ? { others } : {}),
    ...(replies ? { replies: replies.text, replyStarts: replies.starts } : {}),
  };
}

/// `persons` of each view it was asked for: a view's columns never change.
const personsOf = new WeakMap<PromptHeads, PromptHeads>();

function countBefore(heads: PromptHeads, seq: number, unknownFirst = false): number {
  let low = 0;
  let high = heads.length;
  while (low < high) {
    const middle = (low + high) >>> 1;
    const value = heads.seqs[middle]!;
    if (value < seq || (unknownFirst && Number.isNaN(value))) low = middle + 1;
    else high = middle;
  }
  return low;
}

/// Select the same half-open sequence range in the older rail as in the retained tail.
/// A count with no known sequence precedes every known row and survives only an open left edge.
function inRange(heads: PromptHeads, from: number, before: number): PromptHeads {
  const start = countBefore(heads, from);
  const end = countBefore(heads, before);
  const prefix = logicalLength(heads) - heads.length;
  const prior = heads.omitted;
  const open = from === -Infinity;
  const first = prior && !open ? countBefore(prior, from, true) : 0;
  const last = prior ? countBefore(prior, before, true) : 0;
  const count = (open ? prefix - (prior?.length ?? 0) : 0) + last - first;
  if (start === 0 && end === heads.length && count === prefix) return heads;
  if (count <= 0 && start >= end) return PromptHeads.EMPTY;
  if (start === 0 && count === prefix) return withPrefix({ ...heads, length: end }, count, heads.omittedOthers, prior);
  const kept = start >= end ? PromptHeads.EMPTY : spliced(heads, start, end, new Map(), []);
  if (count <= 0) return kept;
  if (count === prefix) return withPrefix(kept, count, heads.omittedOthers, prior);
  const selected = prior && last > first ? spliced(prior, first, last, new Map(), []) : undefined;
  const unknownOthers = open && prior ? Math.max(0, (heads.omittedOthers ?? 0) - countOthers(prior)) : 0;
  return withPrefix(kept, count, unknownOthers + (selected ? countOthers(selected) : 0), selected);
}

const text = (heads: PromptHeads, index: number): string =>
  heads.texts.slice(heads.textStarts[index]!, heads.textStarts[index + 1]!);

const promptId = (heads: PromptHeads, index: number): string | undefined =>
  heads.promptIds === undefined || !heads.promptIdStarts
    ? undefined
    : heads.promptIds.slice(heads.promptIdStarts[index]!, heads.promptIdStarts[index + 1]!) || undefined;

const reply = (heads: PromptHeads, index: number): string =>
  heads.replies === undefined || !heads.replyStarts
    ? ""
    : heads.replies.slice(heads.replyStarts[index]!, heads.replyStarts[index + 1]!);

/// Each columns' promptId → index map, built once on the first lookup: a hover over an indexed tick asked by key and
/// scanned the column, 114 µs a miss at 10k prompts (RFD 0199 §1). Keyed by the columns, so every view (`before`,
/// `length` cuts) shares one; a view checks the index is inside its length.
const idMaps = new WeakMap<Uint32Array, Map<string, number>>();
const idMapOf = (ids: string, starts: Uint32Array, count: number): Map<string, number> => {
  let map = idMaps.get(starts);
  if (map) return map;
  map = new Map();
  for (let index = 0; index < count; index += 1) {
    const from = starts[index]!;
    const to = starts[index + 1]!;
    if (to > from) map.set(ids.slice(from, to), index);
  }
  promptHeadsStats.idScans += count;
  idMaps.set(starts, map);
  return map;
};

export const PromptHeads = {
  EMPTY: of([]),
  of,
  /// The logical count, including any count-only heads outside the retained columns.
  total: logicalLength,
  withPrefix,
  /// The index of rows as a reader holds them (`user-<seq>` ids): tests and galleries.
  fromRows(rows: readonly AcpmuxRow[]): PromptHeads {
    return of(
      rows.map((row) => ({
        seq: Number(row.id.slice("user-".length)),
        at: row.at,
        text: row.text ?? "",
        ...(row.promptId ? { promptId: row.promptId } : {}),
        ...(sentByPerson(row) ? {} : { others: true as const }),
      })),
    );
  },
  seq: (heads: PromptHeads, index: number): number => heads.seqs[index]!,
  id: (heads: PromptHeads, index: number): string => `user-${heads.seqs[index]!}`,
  text,
  promptId,
  /// The reply head of the prompt at `index`, or "" when the index and the held rows had none.
  reply,
  /// Whether the person did not type the prompt at `index`.
  others: isOthers,
  /// Only the prompts the person typed: what the scroll rail ticks (Leo, 2026-11-27: "honestly non-user messages
  /// shouldnt appear in the scroll rail anymore"). `heads` itself when it holds no one else's.
  persons(heads: PromptHeads): PromptHeads {
    if (!heads.omittedOthers && !heads.others?.subarray(0, heads.length).includes(1)) return heads;
    const cached = personsOf.get(heads);
    if (cached) return cached;
    const kept: PromptHead[] = [];
    for (let index = 0; index < heads.length; index += 1)
      if (!isOthers(heads, index)) kept.push(PromptHeads.head(heads, index));
    const omitted = personMetadata(heads);
    const omittedOthers = heads.omittedOthers ?? metadataOthers(heads.omitted ?? PromptHeads.EMPTY);
    const persons = withPrefix(
      of(kept),
      logicalLength(heads) - heads.length - omittedOthers,
      0,
      omitted.length ? omitted : undefined,
    );
    personsOf.set(heads, persons);
    return persons;
  },
  /// The prompt as a row (direct.ts `indexedPromptPlaceholders`).
  row(heads: PromptHeads, index: number): AcpmuxRow {
    const id = promptId(heads, index);
    return {
      id: `user-${heads.seqs[index]!}`,
      version: 1,
      at: heads.ats[index]!,
      kind: "user",
      text: text(heads, index),
      ...(id ? { promptId: id } : {}),
      ...(isOthers(heads, index) ? { untyped: true } : {}),
    };
  },
  /// The prompt at `index` as one head.
  head(heads: PromptHeads, index: number): PromptHead {
    const id = promptId(heads, index);
    return {
      seq: heads.seqs[index]!,
      at: heads.ats[index]!,
      text: text(heads, index),
      ...(id ? { promptId: id } : {}),
      ...(isOthers(heads, index) ? { others: true as const } : {}),
      ...(reply(heads, index) ? { reply: reply(heads, index) } : {}),
    };
  },
  /// `heads`' prompts with seq in [from, before) and `extra`'s there, one a seq (`heads`' wins), oldest first: a
  /// window of the chat keeps the prompts it let go of beside the index's (direct.ts `shedPrompts`, `newerLeft`).
  /// `heads` itself when `extra` adds none and nothing is cut. Head objects only for `extra` when every one it adds
  /// is newer than the kept prompts (`spliced`); else O(the prompts kept + extra) heads.
  merged(heads: PromptHeads, extra: Iterable<PromptHead>, from = -Infinity, before = Infinity): PromptHeads {
    if (heads.omitted || heads.totalLength !== undefined) heads = inRange(heads, from, before);
    const start = countBefore(heads, from);
    const end = countBefore(heads, before);
    const bySeq = new Map<number, PromptHead>();
    // A prompt both hold keeps `heads`' head, with `extra`'s reply when `heads` has none (an index from a daemon that
    // sends no reply heads, and the held rows' turn that had one).
    const replies = new Map<number, string>();
    for (const head of extra) {
      if (head.seq < from || head.seq >= before) continue;
      const at = PromptHeads.indexOfSeq(heads, head.seq);
      if (at < 0) bySeq.set(head.seq, head);
      else if (head.reply && !reply(heads, at)) replies.set(at, head.reply);
    }
    if (bySeq.size === 0 && replies.size === 0 && start === 0) {
      if (end === heads.length) return heads;
      return withPrefix(
        { ...heads, length: end },
        logicalLength(heads) - heads.length,
        heads.omittedOthers,
        heads.omitted,
      );
    }
    // Every added prompt newer than the last kept one (a window's shed prompts after the index's): splice the
    // columns, a head object only for each added prompt. 2.2 ms a shed at 10k prompts as heads (RFD 0199 §1).
    const added = [...bySeq.values()].sort((a, b) => a.seq - b.seq);
    // A nonzero start selects a range from the retained columns, so an omitted count-only
    // prefix is outside the result.  Starting at zero keeps that prefix in the logical range.
    const omitted = start === 0 ? logicalLength(heads) - heads.length : 0;
    if (end === start || added.length === 0 || added[0]!.seq > heads.seqs[end - 1]!)
      return withPrefix(
        spliced(heads, start, end, replies, added),
        omitted,
        heads.omittedOthers,
        start === 0 ? heads.omitted : undefined,
      );
    const list: PromptHead[] = [];
    promptHeadsStats.mergedHeads += end - start;
    for (let index = start; index < end; index += 1) {
      const head = PromptHeads.head(heads, index);
      const filled = replies.get(index);
      list.push(filled ? { ...head, reply: filled } : head);
    }
    list.push(...bySeq.values());
    list.sort((a, b) => a.seq - b.seq);
    return withPrefix(of(list), omitted, heads.omittedOthers, start === 0 ? heads.omitted : undefined);
  },
  /// Each prompt as one head, oldest first (a `merged` of two indexes).
  *heads(heads: PromptHeads): Generator<PromptHead> {
    for (let index = 0; index < heads.length; index += 1) yield PromptHeads.head(heads, index);
  },
  /// The number of prompts before `seq`.
  countBefore,
  /// The prompts before `seq`, sharing these columns: `heads` itself when it holds no later one.
  before(heads: PromptHeads, seq: number): PromptHeads {
    return inRange(heads, -Infinity, seq);
  },
  /// Retain the newest `max` heads while preserving the logical count for a count-only rail prefix.
  tail(heads: PromptHeads, max: number): PromptHeads {
    if (heads.length <= max) return heads;
    const start = Math.max(0, heads.length - max);
    let omittedOthers = heads.omittedOthers ?? 0;
    if (heads.others) for (let index = 0; index < start; index += 1) omittedOthers += heads.others[index]!;
    const omitted = metadataPrefix(heads, start);
    return withPrefix(
      spliced(heads, start, heads.length, new Map(), []),
      logicalLength(heads) - heads.length + start,
      omittedOthers,
      omitted,
    );
  },
  /// Where the prompt at `seq` is, or -1.
  indexOfSeq(heads: PromptHeads, seq: number): number {
    const at = countBefore(heads, seq);
    return at < heads.length && heads.seqs[at] === seq ? at : -1;
  },
  /// Where the prompt keyed by `id` is, or -1. O(1): the columns' map, built on the first lookup (O(n) once).
  indexOfPromptId(heads: PromptHeads, id: string): number {
    const ids = heads.promptIds;
    const starts = heads.promptIdStarts;
    if (ids === undefined || !starts || !id) return -1;
    const at = idMapOf(ids, starts, starts.length - 1).get(id);
    return at !== undefined && at < heads.length ? at : -1;
  },
};
