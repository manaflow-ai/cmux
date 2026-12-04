import { sentByPerson, type AcpmuxRow } from "./model";

/// One prompt as the index names it.
/// `others`: the person did not type it (acpmux's `others`, hub/paging.rs `prompt_index_msg`).
/// `reply`: the start of the turn's reply (its first assistant text), when the index or the held rows had it: the scroll
/// rail's card previews it for a turn outside the held window (RFD 0199 §1), cut to `REPLY_HEAD_CHARS`.
export type PromptHead = { seq: number; at: number; text: string; promptId?: string; others?: true; reply?: string };

/// What of a turn's reply a head keeps: past what the card's preview reads (threadMinimap/model.ts `PREVIEW`, 480
/// chars of spans) with room for the markdown it drops.
export const REPLY_HEAD_CHARS = 600;

/// The most prompts one part holds. An append rebuilds at most the newest part, so a shed costs O(this), not O(every
/// prompt the chat shed before it).
export const PART_PROMPTS = 1024;

/// Operation counts the bound tests read (webviews/test/prompt-heads-bounds.test.ts): `idScans` counts prompts a
/// promptId map was built over, `mergedHeads` the heads a `merged` added, `copiedChars` the characters of text and
/// reply heads written into new parts (an append's copy, which must not grow with the chat).
export const promptHeadsStats = { idScans: 0, mergedHeads: 0, copiedChars: 0 };

/// Up to `PART_PROMPTS` prompts as columns, never changed once built: a view and every later append share it.
export type PromptHeadsPart = {
  readonly length: number;
  readonly seqs: Float64Array;
  readonly ats: Float64Array;
  /// Every prompt's text joined, and where each starts (one more than `seqs`: the last is the end).
  readonly texts: string;
  readonly textStarts: Uint32Array;
  /// The promptIds the same way, when any prompt has one, as the prompts carried them. A promptId an earlier prompt
  /// already has reads as none (`PromptHeads.promptId`), so every prompt's key is its own (railRows.ts `indexedTurn`).
  readonly promptIds?: string;
  readonly promptIdStarts?: Uint32Array;
  /// 1 for each prompt the person did not type (`PromptHead.others`), when any is.
  readonly others?: Uint8Array;
  /// Each prompt's reply head (`PromptHead.reply`) the same way, when any prompt has one; an empty one is none.
  readonly replies?: string;
  readonly replyStarts?: Uint32Array;
};

/// A chat's prompt index (`_acpmux/events` `promptIndex`): each prompt older than the held rows, by seq, oldest first,
/// with its time, the start of its text and its promptId. It is held as columns, never as an object a prompt: a
/// 100k-row chat's 50k prompts were a row, a turn, a tick and a key map entry each in the rail, about 15 MB of the
/// renderer's heap a chat (bench/chat-100k-flat.bench.ts).
///
/// The columns are cut into parts of at most `PART_PROMPTS` prompts. A chat growing live sheds its window's top
/// again and again; each shed appended to one joined column, copying every prompt shed before it, and the copies a
/// grow left behind were the largest live allocation in its renderer (chat-100k-flat grown_x5, GROW_SAMPLE: 86 of 306
/// MB at 60 s, `spliced` < `splicedColumn` < `join`). Parts make an append rebuild only the newest one.
///
/// Plain data, read through the `PromptHeads` functions: a snapshot is copied with `structuredClone` on its way to a
/// gallery's pane, and a copy keeps typed arrays and strings but no class's methods.
export type PromptHeads = {
  /// The prompts this view holds: a prefix of the parts' prompts (`PromptHeads.before`).
  readonly length: number;
  readonly parts: readonly PromptHeadsPart[];
  /// Where each part's first prompt is (one more than `parts`: the last is the parts' total).
  readonly partStarts: Uint32Array;
};

function joined(values: readonly string[]): { text: string; starts: Uint32Array } {
  const starts = new Uint32Array(values.length + 1);
  let at = 0;
  for (let index = 0; index < values.length; index += 1) {
    starts[index] = at;
    at += values[index]!.length;
  }
  starts[values.length] = at;
  promptHeadsStats.copiedChars += at;
  return { text: values.join(""), starts };
}

/// One part from at most `PART_PROMPTS` heads, their promptIds as given.
function partOf(heads: readonly PromptHead[]): PromptHeadsPart {
  const seqs = new Float64Array(heads.length);
  const ats = new Float64Array(heads.length);
  heads.forEach((head, index) => {
    seqs[index] = head.seq;
    ats[index] = head.at;
  });
  const texts = joined(heads.map((head) => head.text));
  const promptIds = heads.some((head) => head.promptId) ? joined(heads.map((head) => head.promptId ?? "")) : undefined;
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

function assembled(parts: readonly PromptHeadsPart[]): PromptHeads {
  const kept = parts.filter((part) => part.length > 0);
  const partStarts = new Uint32Array(kept.length + 1);
  let at = 0;
  kept.forEach((part, index) => {
    partStarts[index] = at;
    at += part.length;
  });
  partStarts[kept.length] = at;
  return { length: at, parts: kept, partStarts };
}

function of(heads: readonly PromptHead[]): PromptHeads {
  const parts: PromptHeadsPart[] = [];
  for (let from = 0; from < heads.length; from += PART_PROMPTS) parts.push(partOf(heads.slice(from, from + PART_PROMPTS)));
  return assembled(parts);
}

/// The part holding prompt `index` (< the parts' total).
function partAt(heads: PromptHeads, index: number): number {
  let low = 0;
  let high = heads.parts.length - 1;
  while (low < high) {
    const middle = (low + high + 1) >>> 1;
    if (heads.partStarts[middle]! <= index) low = middle;
    else high = middle - 1;
  }
  return low;
}

const seqAt = (heads: PromptHeads, index: number): number => {
  const part = partAt(heads, index);
  return heads.parts[part]!.seqs[index - heads.partStarts[part]!]!;
};

const sliceOf = (column: string | undefined, starts: Uint32Array | undefined, local: number): string =>
  column === undefined || !starts ? "" : column.slice(starts[local]!, starts[local + 1]!);

/// A slice handed out of the parts, detached from its column. V8 keeps a slice of 13 or more characters as a view of
/// the whole joined column, so one prompt's text a rail row held kept its part's every text and reply alive, and a
/// growing chat's rows held one dead part (or, before parts, one dead column) per shed.
const detached = (value: string): string => (value.length < 13 ? value : (JSON.parse(JSON.stringify(value)) as string));

/// The prompt at `local` in `part` with its promptId as stored (a repeat not yet dropped).
function storedHead(part: PromptHeadsPart, local: number): PromptHead {
  const id = sliceOf(part.promptIds, part.promptIdStarts, local);
  const reply = sliceOf(part.replies, part.replyStarts, local);
  return {
    seq: part.seqs[local]!,
    at: part.ats[local]!,
    text: sliceOf(part.texts, part.textStarts, local),
    ...(id ? { promptId: id } : {}),
    ...(part.others?.[local] === 1 ? { others: true as const } : {}),
    ...(reply ? { reply } : {}),
  };
}

function storedAt(heads: PromptHeads, index: number): PromptHead {
  const part = partAt(heads, index);
  return storedHead(heads.parts[part]!, index - heads.partStarts[part]!);
}

/// `heads`' prompts [start, end) with `fills`' replies (index → reply, where the prompt had none) and `tail` (seq
/// ascending, every one newer than the last kept) after. A part wholly kept and unfilled is shared as it is; the
/// newest kept part, when short, takes the tail into itself so appends keep parts full. O(parts + PART_PROMPTS +
/// tail) a splice, however many prompts the chat shed before.
function spliced(
  heads: PromptHeads,
  start: number,
  end: number,
  fills: ReadonlyMap<number, string>,
  tail: readonly PromptHead[],
): PromptHeads {
  const out: PromptHeadsPart[] = [];
  let pending: PromptHead[] = [];
  const flush = () => {
    for (let from = 0; from < pending.length; from += PART_PROMPTS)
      out.push(partOf(pending.slice(from, from + PART_PROMPTS)));
    pending = [];
  };
  const fillAt = [...fills.keys()];
  for (let part = 0; part < heads.parts.length; part += 1) {
    const first = heads.partStarts[part]!;
    const after = heads.partStarts[part + 1]!;
    const from = Math.max(first, start);
    const to = Math.min(after, end);
    if (from >= to) continue;
    const filled = fillAt.some((index) => index >= from && index < to);
    if (from === first && to === after && !filled) {
      flush();
      out.push(heads.parts[part]!);
      continue;
    }
    for (let index = from; index < to; index += 1) {
      const head = storedHead(heads.parts[part]!, index - first);
      const fill = fills.get(index);
      pending.push(fill ? { ...head, reply: fill.slice(0, REPLY_HEAD_CHARS) } : head);
    }
  }
  if (tail.length > 0 && pending.length === 0 && out.length > 0 && out.at(-1)!.length < PART_PROMPTS) {
    const last = out.pop()!;
    for (let local = 0; local < last.length; local += 1) pending.push(storedHead(last, local));
  }
  pending.push(...tail);
  flush();
  promptHeadsStats.mergedHeads += tail.length;
  return assembled(out);
}

/// `heads`' first `count` prompts as parts: the parts wholly inside shared, the one `count` cuts rebuilt.
function prefixParts(heads: PromptHeads, count: number): PromptHeadsPart[] {
  const out: PromptHeadsPart[] = [];
  for (let part = 0; part < heads.parts.length; part += 1) {
    const first = heads.partStarts[part]!;
    if (first >= count) break;
    const kept = Math.min(heads.parts[part]!.length, count - first);
    if (kept === heads.parts[part]!.length) out.push(heads.parts[part]!);
    else
      out.push(partOf(Array.from({ length: kept }, (_, local) => storedHead(heads.parts[part]!, local))));
  }
  return out;
}

/// `persons` of each view it was asked for, and of each part (with how many of its first n the person typed).
const personsOf = new WeakMap<PromptHeads, PromptHeads>();
const personsOfPart = new WeakMap<PromptHeadsPart, { part: PromptHeadsPart; typed: Uint32Array }>();

function partPersons(part: PromptHeadsPart): { part: PromptHeadsPart; typed: Uint32Array } {
  const cached = personsOfPart.get(part);
  if (cached) return cached;
  const typed = new Uint32Array(part.length + 1);
  const kept: PromptHead[] = [];
  for (let local = 0; local < part.length; local += 1) {
    typed[local] = kept.length;
    if (part.others?.[local] !== 1) kept.push(storedHead(part, local));
  }
  typed[part.length] = kept.length;
  const persons = { part: kept.length === part.length ? part : partOf(kept), typed };
  personsOfPart.set(part, persons);
  return persons;
}

function countBefore(heads: PromptHeads, seq: number): number {
  let low = 0;
  let high = heads.length;
  while (low < high) {
    const middle = (low + high) >>> 1;
    if (seqAt(heads, middle) < seq) low = middle + 1;
    else high = middle;
  }
  return low;
}

/// Each part's promptId → first index in it, built once on the first lookup: a hover over an indexed tick asked by
/// key and scanned the column, 114 µs a miss at 10k prompts (RFD 0199 §1). Keyed by the part, so every view and every
/// later append that shares it shares its map.
const idMaps = new WeakMap<PromptHeadsPart, Map<string, number>>();
const idMapOf = (part: PromptHeadsPart): Map<string, number> => {
  let map = idMaps.get(part);
  if (map) return map;
  map = new Map();
  if (part.promptIds !== undefined && part.promptIdStarts) {
    for (let local = 0; local < part.length; local += 1) {
      const id = sliceOf(part.promptIds, part.promptIdStarts, local);
      if (id && !map.has(id)) map.set(id, local);
    }
  }
  promptHeadsStats.idScans += part.length;
  idMaps.set(part, map);
  return map;
};

/// Where the prompt keyed by `id` first is, or -1. O(parts) map lookups, each part's map built once.
function indexOfPromptId(heads: PromptHeads, id: string): number {
  if (!id) return -1;
  // Every part's map is built on the first lookup, so later ones (a hover each) build none.
  let found = -1;
  for (let part = 0; part < heads.parts.length; part += 1) {
    const first = heads.partStarts[part]!;
    if (heads.parts[part]!.promptIds === undefined) continue;
    const map = idMapOf(heads.parts[part]!);
    if (found >= 0) continue;
    const local = map.get(id);
    if (local !== undefined) found = first + local;
  }
  return found < heads.length ? found : -1;
}

const text = (heads: PromptHeads, index: number): string => {
  const part = partAt(heads, index);
  const columns = heads.parts[part]!;
  return detached(sliceOf(columns.texts, columns.textStarts, index - heads.partStarts[part]!));
};

/// The promptId of the prompt at `index`, or undefined when it has none or an earlier prompt has the same one.
const promptId = (heads: PromptHeads, index: number): string | undefined => {
  const part = partAt(heads, index);
  const columns = heads.parts[part]!;
  const id = sliceOf(columns.promptIds, columns.promptIdStarts, index - heads.partStarts[part]!);
  return id && indexOfPromptId(heads, id) === index ? detached(id) : undefined;
};

const reply = (heads: PromptHeads, index: number): string => {
  const part = partAt(heads, index);
  const columns = heads.parts[part]!;
  return detached(sliceOf(columns.replies, columns.replyStarts, index - heads.partStarts[part]!));
};

const isOthers = (heads: PromptHeads, index: number): boolean => {
  const part = partAt(heads, index);
  return heads.parts[part]!.others?.[index - heads.partStarts[part]!] === 1;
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
  seq: (heads: PromptHeads, index: number): number => seqAt(heads, index),
  id: (heads: PromptHeads, index: number): string => `user-${seqAt(heads, index)}`,
  text,
  promptId,
  /// The reply head of the prompt at `index`, or "" when the index and the held rows had none.
  reply,
  /// Whether the person did not type the prompt at `index`.
  others: isOthers,
  /// Only the prompts the person typed: what the scroll rail ticks (Leo, 2026-11-27: "honestly non-user messages
  /// shouldnt appear in the scroll rail anymore"). `heads` itself when it holds no one else's. Each part's persons are
  /// built once and shared by every view and append that keeps the part.
  persons(heads: PromptHeads): PromptHeads {
    const cached = personsOf.get(heads);
    if (cached) return cached;
    let anyOthers = false;
    for (let part = 0; part < heads.parts.length && heads.partStarts[part]! < heads.length; part += 1) {
      const others = heads.parts[part]!.others;
      const covered = Math.min(heads.parts[part]!.length, heads.length - heads.partStarts[part]!);
      if (others && others.subarray(0, covered).includes(1)) {
        anyOthers = true;
        break;
      }
    }
    if (!anyOthers) return heads;
    const parts: PromptHeadsPart[] = [];
    let length = 0;
    for (let part = 0; part < heads.parts.length && heads.partStarts[part]! < heads.length; part += 1) {
      const covered = Math.min(heads.parts[part]!.length, heads.length - heads.partStarts[part]!);
      const persons = partPersons(heads.parts[part]!);
      parts.push(persons.part);
      length += persons.typed[covered]!;
    }
    const all = assembled(parts);
    const view = length === all.length ? all : { ...all, length };
    personsOf.set(heads, view);
    return view;
  },
  /// The prompt as a row (direct.ts `indexedPromptPlaceholders`).
  row(heads: PromptHeads, index: number): AcpmuxRow {
    const id = promptId(heads, index);
    return {
      id: `user-${seqAt(heads, index)}`,
      version: 1,
      at: storedAt(heads, index).at,
      kind: "user",
      text: text(heads, index),
      ...(id ? { promptId: id } : {}),
      ...(isOthers(heads, index) ? { untyped: true } : {}),
    };
  },
  /// The prompt at `index` as one head.
  head(heads: PromptHeads, index: number): PromptHead {
    const { promptId: _, text: shown, reply: replyHead, ...stored } = storedAt(heads, index);
    const id = promptId(heads, index);
    return {
      ...stored,
      text: detached(shown),
      ...(id ? { promptId: id } : {}),
      ...(replyHead ? { reply: detached(replyHead) } : {}),
    };
  },
  /// `heads`' prompts with seq in [from, before) and `extra`'s there, one a seq (`heads`' wins), oldest first: a
  /// window of the chat keeps the prompts it let go of beside the index's (direct.ts `shedPrompts`, `newerLeft`).
  /// `heads` itself when `extra` adds none and nothing is cut. When every prompt `extra` adds is newer than the kept
  /// ones (a window's shed prompts after the index's), the kept parts are shared (`spliced`); else O(the prompts
  /// kept + extra) heads.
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
    const added = [...bySeq.values()]
      .sort((a, b) => a.seq - b.seq)
      .map((head) => (head.reply ? { ...head, reply: head.reply.slice(0, REPLY_HEAD_CHARS) } : head));
    if (end === start || added.length === 0 || added[0]!.seq > seqAt(heads, end - 1))
      return spliced(heads, start, end, replies, added);
    const list: PromptHead[] = [];
    promptHeadsStats.mergedHeads += end - start;
    for (let index = start; index < end; index += 1) {
      const head = storedAt(heads, index);
      const filled = replies.get(index);
      list.push(filled ? { ...head, reply: filled } : head);
    }
    list.push(...added);
    list.sort((a, b) => a.seq - b.seq);
    return of(list);
  },
  /// `heads`' prompts, then `after`'s, sharing both's parts (only a part a view's length cuts is rebuilt), when every
  /// prompt of `after` is newer than every one of `heads`; else undefined (`merged` handles an overlap). The rail's
  /// earlier prompts are the index's then the window's shed ones (direct.ts `earlierPrompts`): joining them by
  /// `merged` made every shed prompt a head again on each shed.
  concatAfter(heads: PromptHeads, after: PromptHeads): PromptHeads | undefined {
    if (after.length === 0) return heads;
    if (heads.length === 0) return after;
    if (seqAt(after, 0) <= seqAt(heads, heads.length - 1)) return undefined;
    return assembled([...prefixParts(heads, heads.length), ...prefixParts(after, after.length)]);
  },
  /// Each prompt as one head, oldest first (a `merged` of two indexes).
  *heads(heads: PromptHeads): Generator<PromptHead> {
    for (let index = 0; index < heads.length; index += 1) yield PromptHeads.head(heads, index);
  },
  /// The number of prompts before `seq`.
  countBefore,
  /// The prompts before `seq`, sharing these parts: `heads` itself when it holds no later one.
  before(heads: PromptHeads, seq: number): PromptHeads {
    const end = countBefore(heads, seq);
    return end === heads.length ? heads : { ...heads, length: end };
  },
  /// Where the prompt at `seq` is, or -1.
  indexOfSeq(heads: PromptHeads, seq: number): number {
    const at = countBefore(heads, seq);
    return at < heads.length && seqAt(heads, at) === seq ? at : -1;
  },
  /// Where the prompt keyed by `id` is, or -1. O(parts): each part's map, built on its first lookup (O(part) once).
  indexOfPromptId,
};
