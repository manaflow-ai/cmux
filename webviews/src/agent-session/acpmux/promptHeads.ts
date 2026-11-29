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
};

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

/// `persons` of each view it was asked for: a view's columns never change.
const personsOf = new WeakMap<PromptHeads, PromptHeads>();

function countBefore(heads: PromptHeads, seq: number): number {
  let low = 0;
  let high = heads.length;
  while (low < high) {
    const middle = (low + high) >>> 1;
    if (heads.seqs[middle]! < seq) low = middle + 1;
    else high = middle;
  }
  return low;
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
    if (!heads.others || !heads.others.subarray(0, heads.length).includes(1)) return heads;
    const cached = personsOf.get(heads);
    if (cached) return cached;
    const kept: PromptHead[] = [];
    for (let index = 0; index < heads.length; index += 1)
      if (!isOthers(heads, index)) kept.push(PromptHeads.head(heads, index));
    const persons = of(kept);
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
  /// `heads` itself when `extra` adds none and nothing is cut. O(the prompts kept + extra).
  merged(heads: PromptHeads, extra: Iterable<PromptHead>, from = -Infinity, before = Infinity): PromptHeads {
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
    if (bySeq.size === 0 && replies.size === 0 && start === 0)
      return end === heads.length ? heads : { ...heads, length: end };
    const list: PromptHead[] = [];
    promptHeadsStats.mergedHeads += end - start;
    for (let index = start; index < end; index += 1) {
      const head = PromptHeads.head(heads, index);
      const filled = replies.get(index);
      list.push(filled ? { ...head, reply: filled } : head);
    }
    list.push(...bySeq.values());
    list.sort((a, b) => a.seq - b.seq);
    return of(list);
  },
  /// The number of prompts before `seq`.
  countBefore,
  /// The prompts before `seq`, sharing these columns: `heads` itself when it holds no later one.
  before(heads: PromptHeads, seq: number): PromptHeads {
    const end = countBefore(heads, seq);
    return end === heads.length ? heads : { ...heads, length: end };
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
