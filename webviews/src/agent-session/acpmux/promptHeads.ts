import { sentByPerson, type AcpmuxRow } from "./model";

/// One prompt as the index names it.
/// `others`: the person did not type it (acpmux's `others`, hub/paging.rs `prompt_index_msg`).
export type PromptHead = { seq: number; at: number; text: string; promptId?: string; others?: true };

/// A chat's prompt index (`_acpmux/events` `promptIndex`): each prompt older than the held rows, by seq, oldest first,
/// with its time, the start of its text and its promptId. It is held as columns, never as an object a prompt: a
/// 100k-row chat's 50k prompts were a row, a turn, a tick and a key map entry each in the rail, about 15 MB of the
/// renderer's heap a chat (bench/chat-100k-flat.bench.ts). Readers ask for one prompt at a time (railRows.ts names
/// only the rows it draws or looks up).
///
/// Plain data, read through the `PromptHeads` functions: a snapshot is copied with `structuredClone` on its way to a
/// gallery's pane, and a copy keeps typed arrays, arrays and strings but no class's methods.
///
/// The columns are shared by every view of them and may hold more than a view's `length` (spare capacity, or prompts
/// a newer view appended): a view reads only its prefix. `appended` writes past the newest view in place, so a chat
/// that sheds its oldest prompts into the earlier list (direct.ts `shownEarlierPrompts`) adds each at O(1), never
/// copying the prompts it already let go of: a copy per shed was O(every prompt) and the chat grown live to 400k rows
/// stopped drawing its newest turn (bench/chat-felt-scroll.bench.ts).
export type PromptHeads = {
  /// The prompts this view holds: a prefix of the columns (`PromptHeads.before`).
  readonly length: number;
  readonly seqs: Float64Array;
  readonly ats: Float64Array;
  /// Each prompt's text (the start of it), by index: `texts.length` is how many the columns hold.
  readonly texts: readonly string[];
  /// The promptIds the same way, when any prompt has one. A promptId an earlier prompt already has is left out (an
  /// empty string), so every prompt's key is its own (railRows.ts `indexedTurn`; model.ts `ticksOf` did the same).
  readonly promptIds?: readonly string[];
  /// 1 for each prompt the person did not type (`PromptHead.others`), when any is.
  readonly others?: Uint8Array;
};

/// Columns of `heads.length + more` prompts at least: `heads`' own when they have the room, else copies with twice
/// the room, so a run of appends copies each prompt O(1) times.
function grown(column: Float64Array, used: number, need: number): Float64Array {
  if (column.length >= need) return column;
  const next = new Float64Array(Math.max(need, 2 * column.length, 16));
  next.set(column.subarray(0, used));
  return next;
}

function grownBytes(column: Uint8Array | undefined, used: number, need: number): Uint8Array {
  if (column && column.length >= need) return column;
  const next = new Uint8Array(Math.max(need, 2 * (column?.length ?? 0), 16));
  if (column) next.set(column.subarray(0, used));
  return next;
}

/// The promptIds a column set holds, built once when an append first names one (`appended`).
const seenIds = new WeakMap<readonly string[], Set<string>>();

function of(heads: readonly PromptHead[]): PromptHeads {
  const seqs = new Float64Array(heads.length);
  const ats = new Float64Array(heads.length);
  heads.forEach((head, index) => {
    seqs[index] = head.seq;
    ats[index] = head.at;
  });
  const texts = heads.map((head) => head.text);
  const seen = new Set<string>();
  const ids = heads.map((head) => {
    const id = head.promptId ?? "";
    if (!id || seen.has(id)) return "";
    seen.add(id);
    return id;
  });
  const others = heads.some((head) => head.others)
    ? Uint8Array.from(heads, (head) => (head.others ? 1 : 0))
    : undefined;
  return {
    length: heads.length,
    seqs,
    ats,
    texts,
    ...(seen.size ? { promptIds: ids } : {}),
    ...(others ? { others } : {}),
  };
}

/// `heads` then `extra` (each newer than every prompt in `heads` and than the one before it), in one view. Written in
/// place past `heads` when it is the newest view of its columns, else into copies: O(extra) amortized, whatever
/// `heads` holds.
function appended(heads: PromptHeads, extra: readonly PromptHead[]): PromptHeads {
  if (extra.length === 0) return heads;
  const used = heads.length;
  const need = used + extra.length;
  const inPlace = heads.texts.length === used && Array.isArray(heads.texts);
  const texts = (inPlace ? heads.texts : heads.texts.slice(0, used)) as string[];
  const anyId = extra.some((head) => head.promptId);
  let promptIds = heads.promptIds
    ? ((inPlace ? heads.promptIds : heads.promptIds.slice(0, used)) as string[])
    : anyId
      ? new Array<string>(used).fill("")
      : undefined;
  const seqs = grown(inPlace ? heads.seqs : heads.seqs.slice(0, used), used, need);
  const ats = grown(inPlace ? heads.ats : heads.ats.slice(0, used), used, need);
  const anyOthers = extra.some((head) => head.others);
  const others =
    heads.others || anyOthers
      ? grownBytes(inPlace ? heads.others : heads.others?.slice(0, used), used, need)
      : undefined;
  let seen: Set<string> | undefined;
  if (promptIds && anyId) {
    seen = seenIds.get(promptIds);
    if (!seen) {
      seen = new Set(promptIds.slice(0, used).filter(Boolean));
      seenIds.set(promptIds, seen);
    }
  }
  extra.forEach((head, offset) => {
    const at = used + offset;
    seqs[at] = head.seq;
    ats[at] = head.at;
    texts.push(head.text);
    if (promptIds) {
      const id = head.promptId ?? "";
      if (id && seen && !seen.has(id)) {
        seen.add(id);
        promptIds.push(id);
      } else promptIds.push("");
    }
    if (others) others[at] = head.others ? 1 : 0;
  });
  if (promptIds && !promptIds.some(Boolean)) promptIds = undefined;
  return {
    length: need,
    seqs,
    ats,
    texts,
    ...(promptIds ? { promptIds } : {}),
    ...(others ? { others } : {}),
  };
}

const isOthers = (heads: PromptHeads, index: number): boolean => heads.others?.[index] === 1;

/// `persons` of each view it was asked for: a view's columns never change.
const personsOf = new WeakMap<PromptHeads, PromptHeads>();
/// The newest `persons` read of each column set (by its texts column) and how many prompts it read: the columns'
/// prefix never changes, so a longer view reads on from there.
const personsRead = new WeakMap<readonly string[], { read: number; persons: PromptHeads }>();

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

const text = (heads: PromptHeads, index: number): string => heads.texts[index] ?? "";

const promptId = (heads: PromptHeads, index: number): string | undefined => heads.promptIds?.[index] || undefined;

export const PromptHeads = {
  EMPTY: of([]),
  of,
  appended,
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
  /// Whether the person did not type the prompt at `index`.
  others: isOthers,
  /// Only the prompts the person typed: what the scroll rail ticks (Leo, 2026-11-27: "honestly non-user messages
  /// shouldnt appear in the scroll rail anymore"). `heads` itself when it holds no one else's.
  /// A view `appended` grew from reads on from where the last one of its columns stopped: O(the prompts new to it).
  persons(heads: PromptHeads): PromptHeads {
    const cached = personsOf.get(heads);
    if (cached) return cached;
    const last = personsRead.get(heads.texts);
    if (!last && (!heads.others || !heads.others.subarray(0, heads.length).includes(1))) return heads;
    const from = last && last.read <= heads.length ? last.read : 0;
    let persons = from > 0 ? last!.persons : PromptHeads.EMPTY;
    const kept: PromptHead[] = [];
    for (let index = from; index < heads.length; index += 1)
      if (!isOthers(heads, index)) kept.push(PromptHeads.head(heads, index));
    persons = from > 0 ? appended(persons, kept) : of(kept);
    personsOf.set(heads, persons);
    if (!last || last.read <= heads.length) personsRead.set(heads.texts, { read: heads.length, persons });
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
    };
  },
  /// `heads`' prompts with seq in [from, before) and `extra`'s there, one a seq (`heads`' wins), oldest first: a
  /// window of the chat keeps the prompts it let go of beside the index's (direct.ts `shedPrompts`, `newerLeft`).
  /// `heads` itself when `extra` adds none and nothing is cut. O(the prompts kept + extra).
  merged(heads: PromptHeads, extra: Iterable<PromptHead>, from = -Infinity, before = Infinity): PromptHeads {
    const start = countBefore(heads, from);
    const end = countBefore(heads, before);
    const bySeq = new Map<number, PromptHead>();
    for (const head of extra)
      if (head.seq >= from && head.seq < before && PromptHeads.indexOfSeq(heads, head.seq) < 0)
        bySeq.set(head.seq, head);
    if (bySeq.size === 0 && start === 0) return end === heads.length ? heads : { ...heads, length: end };
    const list: PromptHead[] = [];
    for (let index = start; index < end; index += 1) list.push(PromptHeads.head(heads, index));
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
  /// Where the prompt keyed by `id` is, or -1. A scan of the column: callers keep what they found.
  indexOfPromptId(heads: PromptHeads, id: string): number {
    const ids = heads.promptIds;
    if (ids === undefined) return -1;
    for (let index = 0; index < heads.length; index += 1) if (ids[index] === id) return index;
    return -1;
  },
};
