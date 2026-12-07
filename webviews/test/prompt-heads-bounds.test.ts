// l10n-allow-file: fixture transcript text, never shipped UI.
// RFD 0199 §1: the scroll rail's turn heads. An older turn keeps its reply preview once its page leaves the held
// window, and the lookups the rail makes per hover stay flat from 1k to 10k turns. Operation counts, not wall
// times, so a loaded runner cannot flake them.
import { expect, test } from "bun:test";
import { PART_PROMPTS, PromptHeads, promptHeadsStats, type PromptHead } from "../src/agent-session/acpmux/promptHeads";
import { indexedTurn, turnRows } from "../src/agent-session/acpmux/threadMinimap/railRows";

const heads = (count: number, withReply = true): PromptHead[] =>
  Array.from({ length: count }, (_, index) => ({
    seq: index * 4 + 1,
    at: index,
    text: `Question ${index}`,
    promptId: `p-${index}`,
    ...(withReply ? { reply: `Answer ${index}.\n\nA second paragraph.` } : {}),
  }));

test("older turn keeps its reply preview after its page is shed", () => {
  // 10k turns: the index (from a daemon that sends no reply heads) names the oldest 9,970, the window shed the
  // 30 after them with the replies its rows held (direct.ts `promptsHeldIn`).
  const all = heads(10_000);
  const index = PromptHeads.of(all.slice(0, 9_970).map(({ reply: _, ...head }) => head));
  const shed = all.slice(9_970);
  const earlier = PromptHeads.merged(index, shed);
  const rows = turnRows([], 0, "chat", earlier);
  const shedTurn = rows.at(9_975)!;
  expect(shedTurn.reply.length).toBeGreaterThan(0);
  expect(shedTurn.reply[0]!.spans[0]!.text).toBe("Answer 9975.");
  // A turn the index names and no window held has no head yet: it shows its prompt, never another turn's reply.
  expect(rows.at(0)!.reply).toEqual([]);
});

test("a prompt both the index and the shed window hold takes the shed reply", () => {
  const all = heads(50);
  const index = PromptHeads.of(all.map(({ reply: _, ...head }) => head));
  const merged = PromptHeads.merged(index, all.slice(10, 20));
  expect(merged.length).toBe(50);
  expect(PromptHeads.reply(merged, 15)).toBe(all[15]!.reply!);
  expect(PromptHeads.reply(merged, 25)).toBe("");
  expect(indexedTurn(merged, "chat", 15).reply.length).toBeGreaterThan(0);
});

test("an index with reply heads previews every turn and round-trips them", () => {
  const all = heads(100);
  const columns = PromptHeads.of(all);
  expect(PromptHeads.head(columns, 42)).toEqual(all[42]!);
  expect(indexedTurn(columns, "chat", 42).reply[0]!.spans[0]!.text).toBe("Answer 42.");
  // structuredClone keeps the columns (a gallery's snapshot copy).
  expect(PromptHeads.reply(structuredClone(columns), 42)).toBe(all[42]!.reply!);
});

test("promptId lookup is O(1) on a hit, one build per columns", () => {
  const perLookup = (count: number) => {
    const columns = PromptHeads.of(heads(count, false));
    PromptHeads.indexOfPromptId(columns, "p-0");
    const built = promptHeadsStats.idScans;
    for (let index = 0; index < count; index += 1)
      expect(PromptHeads.indexOfPromptId(columns, `p-${index}`)).toBe(index);
    // A view of the same columns shares the map and still checks its own length.
    const view = PromptHeads.before(columns, 4 * 10 + 1);
    expect(PromptHeads.indexOfPromptId(view, "p-9")).toBe(9);
    expect(PromptHeads.indexOfPromptId(view, "p-10")).toBe(-1);
    return (promptHeadsStats.idScans - built) / count;
  };
  expect(perLookup(1_000)).toBe(0);
  expect(perLookup(10_000)).toBe(0);
});

test("rail key lookup finds an indexed prompt by its promptId key", () => {
  const columns = PromptHeads.of(heads(10_000, false));
  const rows = turnRows([], 0, "chat", columns);
  expect(rows.keyIndex("chat#prompt-p-9999")).toBe(9_999);
  expect(rows.keyIndex("chat#prompt-missing")).toBeUndefined();
});

// RFD 0199 §1: a shed appends to the index without rebuilding it. Heads built a merge stay the shed's 30 at 1k and 10k.
test("an append merge builds a head only for each shed prompt, at 1k and 10k", () => {
  for (const count of [1_000, 10_000]) {
    const all = heads(count);
    const index = PromptHeads.of(all.slice(0, count - 30).map(({ reply: _, ...head }) => head));
    PromptHeads.indexOfPromptId(index, "p-0");
    const before = promptHeadsStats.mergedHeads;
    const merged = PromptHeads.merged(index, all.slice(count - 30));
    expect(promptHeadsStats.mergedHeads - before).toBe(30);
    expect(merged.length).toBe(count);
  }
});

// The spliced columns read back as the heads `of` builds from the same prompts: cut, reply fills, others, dup ids.
test("a spliced merge equals the merge rebuilt from heads", () => {
  const all = heads(200).map((head, index) => ({
    ...head,
    ...(index % 7 === 0 ? { others: true as const } : {}),
    ...(index === 190 ? { promptId: "p-3" } : {}),
  }));
  const index = PromptHeads.of(
    all.slice(0, 150).map(({ reply: _, ...head }) => (head.seq % 3 ? head : { ...head, reply: "kept" })),
  );
  const extra = [...all.slice(140, 145), ...all.slice(150, 200)];
  for (const [from, before] of [
    [-Infinity, Infinity],
    [all[20]!.seq, Infinity],
    [all[20]!.seq, all[180]!.seq],
  ] as const) {
    const merged = PromptHeads.merged(index, extra, from, before);
    const expected: PromptHead[] = [];
    for (let at = 0; at < index.length; at += 1) {
      const head = PromptHeads.head(index, at);
      if (head.seq < from || head.seq >= before) continue;
      const fill = extra.find((e) => e.seq === head.seq);
      expected.push(fill?.reply && !head.reply ? { ...head, reply: fill.reply } : head);
    }
    for (const head of all.slice(150, 200)) if (head.seq >= from && head.seq < before) expected.push(head);
    const rebuilt = PromptHeads.of(expected);
    expect(merged.length).toBe(rebuilt.length);
    for (let at = 0; at < merged.length; at += 1)
      expect(PromptHeads.head(merged, at)).toEqual(PromptHeads.head(rebuilt, at));
    const cloned = structuredClone(merged);
    for (let at = 0; at < merged.length; at += 1) expect(PromptHeads.head(cloned, at)).toEqual(PromptHeads.head(rebuilt, at));
  }
});

// chats-flat-at-any-length: a chat growing live sheds its window's top again and again. Each shed copied every prompt
// shed before it into one joined column (chat-100k-flat grown_x5: 86 of 306 MB live at 60 s in `splicedColumn`).
// An append now rebuilds at most the newest part: the characters it copies stay flat from 1k to 20k prompts.
test("an append copies at most one part of text, at 1k and 20k shed prompts", () => {
  const copiedAppending = (count: number) => {
    const all = heads(count + 30);
    let shed = PromptHeads.EMPTY;
    for (let from = 0; from < count; from += 30) shed = PromptHeads.merged(shed, all.slice(from, Math.min(from + 30, count)));
    const before = promptHeadsStats.copiedChars;
    const grown = PromptHeads.merged(shed, all.slice(count, count + 30));
    expect(grown.length).toBe(count + 30);
    expect(PromptHeads.head(grown, count + 7)).toEqual(all[count + 7]!);
    expect(PromptHeads.head(grown, 3)).toEqual(all[3]!);
    return promptHeadsStats.copiedChars - before;
  };
  const one = (heads(1)[0]!.text.length + heads(1)[0]!.reply!.length + 8) * (PART_PROMPTS + 30);
  expect(copiedAppending(1_000)).toBeLessThan(one);
  expect(copiedAppending(20_000)).toBeLessThan(one);
});

test("concatAfter shares both's parts and reads as the merge", () => {
  const all = heads(5_000);
  const index = PromptHeads.of(all.slice(0, 3_000).map(({ reply: _, ...head }) => head));
  const shed = PromptHeads.of(all.slice(3_000));
  const joinedHeads = PromptHeads.concatAfter(index, shed)!;
  expect(joinedHeads.parts[0]).toBe(index.parts[0]);
  expect(joinedHeads.parts.at(-1)).toBe(shed.parts.at(-1));
  const merged = PromptHeads.merged(index, PromptHeads.heads(shed));
  expect(joinedHeads.length).toBe(merged.length);
  for (const at of [0, 1_023, 1_024, 2_999, 3_000, 4_999])
    expect(PromptHeads.head(joinedHeads, at)).toEqual(PromptHeads.head(merged, at));
  // An overlap is the merge's to do.
  expect(PromptHeads.concatAfter(shed, index)).toBeUndefined();
});

test("a promptId repeated in a later part keys only its first prompt", () => {
  const all = heads(2_100, false).map((head, index) => (index === 2_050 ? { ...head, promptId: "p-5" } : head));
  const columns = PromptHeads.of(all);
  expect(columns.parts.length).toBe(3);
  expect(PromptHeads.indexOfPromptId(columns, "p-5")).toBe(5);
  expect(PromptHeads.promptId(columns, 5)).toBe("p-5");
  expect(PromptHeads.promptId(columns, 2_050)).toBeUndefined();
  expect(PromptHeads.head(columns, 2_050).promptId).toBeUndefined();
});
