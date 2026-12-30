// l10n-allow-file: unit test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import {
  newReferenceScopeCache,
  OPEN,
  referenceScopes,
  setReferenceChat,
  turnOpener,
} from "../src/agent-session/acpmux/conversation/bareReferences";
import {
  foldIncoming,
  minimapTurns,
  replyMore,
  type MinimapTurns,
} from "../src/agent-session/acpmux/threadMinimap/model";
import { resetGithubRefs, resolveBare } from "../src/githubRefsStore";

const row = (seq: number, kind: string, text: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id: `${kind}-${seq}`,
  version: 1,
  at: seq,
  seq,
  kind,
  text,
  ...extra,
});

function chat(from: number, to: number, every = 3, lead = 0): AcpmuxRow[] {
  const rows: AcpmuxRow[] = [];
  for (let seq = from; seq < from + lead; seq += 1) rows.push(row(seq, "assistant", `leading ${seq}`));
  for (let seq = from + lead; seq < to; seq += 1) {
    const k = (seq - from - lead) % every;
    rows.push(
      k === 0
        ? row(seq, "user", `Prompt ${seq}`)
        : k === 1
          ? row(seq, "assistant", `Reply ${seq}`)
          : row(seq, "tool", `tool ${seq}`),
    );
  }
  return rows;
}

const plain = (read: MinimapTurns) => ({
  turns: read.turns.map(({ index, id, key, prompt, reply, replyAt, from, others, metadata }) => ({
    index,
    id,
    key,
    prompt,
    reply,
    replyAt,
    from,
    others,
    metadata,
  })),
  ticks: read.ticks.map((tick) => ({ ...tick })),
});

const freshRead = (rows: readonly AcpmuxRow[], session: string) =>
  plain(
    minimapTurns(
      rows.map((r) => ({ ...r })),
      session,
    ),
  );

describe("minimapTurns incremental ticks and older-page prepends", () => {
  test("tail prompt edits and appends preserve kept tick objects and resolve duplicate promptIds", () => {
    const base = [
      row(1, "user", "First", { promptId: "dup-1" }),
      row(2, "assistant", "Answer 1"),
      row(3, "user", "Second", { promptId: "p-2" }),
      row(4, "assistant", "Answer 2"),
      row(5, "user", "Tail prompt", { promptId: "p-3" }),
    ];
    const read0 = minimapTurns(base, "tail-s");

    // Edit tail prompt text (same id, same promptId): ticks 0..1 stay identical objects.
    const edited = [...base.slice(0, -1), { ...base[4]!, version: 2, text: "Tail prompt edited" }];
    const read1 = minimapTurns(edited, "tail-s", read0, { base, rows: edited, from: 4 });
    expect(plain(read1)).toEqual(freshRead(edited, "tail-s"));
    expect(read1.ticks[0]).toBe(read0.ticks[0]!);
    expect(read1.ticks[1]).toBe(read0.ticks[1]!);
    expect(read1.ticks[2]!.prompt).toBe("Tail prompt edited");

    // Append a new prompt colliding with an earlier promptId ("dup-1"): must get repeatKey.
    const dupRow = row(6, "user", "Retry of first", { promptId: "dup-1" });
    const withDup = [...edited, dupRow];
    const read2 = minimapTurns(withDup, "tail-s", read1, { base: edited, rows: withDup, from: 5 });
    expect(plain(read2)).toEqual(freshRead(withDup, "tail-s"));
    expect(read2.ticks[0]!.key).toBe("tail-s#prompt-dup-1");
    expect(read2.ticks[3]!.key).toBe("tail-s#prompt-dup-1#user-6");
    expect(read2.ticks[0]).toBe(read1.ticks[0]!);
    expect(read2.ticks[1]).toBe(read1.ticks[1]!);
    expect(read2.ticks[2]).toBe(read1.ticks[2]!);
  });

  test("dropped React renders rewind TickKeyStore cleanly for both tail edits and older-page prepends", () => {
    const base = chat(100, 130, 3);
    const committed = minimapTurns(base, "rewind-s");

    // Speculative render 1: appends a prompt with promptId "shared".
    const spec1Rows = [...base, row(200, "user", "Spec 1", { promptId: "shared" })];
    const spec1 = minimapTurns(spec1Rows, "rewind-s", committed, { base, rows: spec1Rows, from: base.length });
    expect(plain(spec1)).toEqual(freshRead(spec1Rows, "rewind-s"));

    // Speculative render 2 chained on spec1: appends another prompt with promptId "shared" (gets repeatKey).
    const spec2Rows = [...spec1Rows, row(201, "user", "Spec 2", { promptId: "shared" })];
    const spec2 = minimapTurns(spec2Rows, "rewind-s", spec1, {
      base: spec1Rows,
      rows: spec2Rows,
      from: spec1Rows.length,
    });
    expect(plain(spec2)).toEqual(freshRead(spec2Rows, "rewind-s"));

    // Both speculative renders are dropped; retry from `committed` with a single prompt "shared".
    // If TickKeyStore failed to rewind, "shared" would falsely look taken and get repeatKey!
    const retryRows = [...base, row(202, "user", "Committed retry", { promptId: "shared" })];
    const retry = minimapTurns(retryRows, "rewind-s", committed, { base, rows: retryRows, from: base.length });
    expect(plain(retry)).toEqual(freshRead(retryRows, "rewind-s"));
    expect(retry.ticks.at(-1)!.key).toBe("rewind-s#prompt-shared");

    // Now drop an older-page prepend and retry from `retry` with a different older page sharing a promptId.
    const droppedPage = [row(50, "user", "Dropped older", { promptId: "older-shared" }), row(51, "assistant", "r")];
    const droppedPrependRows = [...droppedPage, ...retryRows];
    const droppedPrepend = minimapTurns(droppedPrependRows, "rewind-s", retry, {
      base: retryRows,
      rows: droppedPrependRows,
      from: 0,
    });
    expect(plain(droppedPrepend)).toEqual(freshRead(droppedPrependRows, "rewind-s"));

    const realPage = [row(52, "user", "Real older", { promptId: "older-shared" }), row(53, "assistant", "r")];
    const realPrependRows = [...realPage, ...retryRows];
    const realPrepend = minimapTurns(realPrependRows, "rewind-s", retry, {
      base: retryRows,
      rows: realPrependRows,
      from: 0,
    });
    expect(plain(realPrepend)).toEqual(freshRead(realPrependRows, "rewind-s"));
    expect(realPrepend.ticks[0]!.key).toBe("rewind-s#prompt-older-shared");
  });

  test("deep branch past rewind cap and duplicate row ids fall back to full ticksOf accurately", () => {
    const base = chat(100, 121, 3);
    const root = minimapTurns(base, "branch-s");
    // Advance 10 steps (> MAX_TICK_REWIND = 8) along one branch, then branch again from `root`.
    let cur = root;
    let rows = base;
    for (let i = 0; i < 10; i += 1) {
      const next = [...rows, row(300 + i, "user", `Step ${i}`, { promptId: `step-${i}` })];
      cur = minimapTurns(next, "branch-s", cur, { base: rows, rows: next, from: rows.length });
      rows = next;
    }
    const branched = [...base, row(400, "user", "From root", { promptId: "step-0" })];
    const result = minimapTurns(branched, "branch-s", root, { base, rows: branched, from: base.length });
    expect(plain(result)).toEqual(freshRead(branched, "branch-s"));
    expect(result.ticks.at(-1)!.key).toBe("branch-s#prompt-step-0");

    // Duplicate row id in tail must match full ticksOf without poisoning the store.
    const dupIdRows = [...base, { ...base[0]!, text: "Duplicate id tail" }];
    const dupResult = minimapTurns(dupIdRows, "branch-s", root, { base, rows: dupIdRows, from: base.length });
    expect(plain(dupResult)).toEqual(freshRead(dupIdRows, "branch-s"));
  });

  test("moved turns preserve replyMore expanded excerpts, folded incoming replies, and streaming reuse", () => {
    const longReply = Array.from({ length: 40 }, (_, i) => `Sentence ${i} with enough words to overflow preview.`).join(
      " ",
    );
    const base = [
      row(100, "user", "First"),
      row(101, "assistant", "Short"),
      row(102, "user", "Incoming 1", {
        incoming: { kind: "message", message: { name: "worker-a", text: "Incoming 1", raw: "Incoming 1" } },
      }),
      row(103, "assistant", "Middle"),
      row(104, "user", "Incoming 2", {
        incoming: { kind: "message", message: { name: "worker-b", text: "Incoming 2", raw: "Incoming 2" } },
      }),
      row(105, "assistant", longReply),
    ];
    const before = minimapTurns(base, "more-s");
    const longBefore = replyMore(before.turns[2]!);
    expect(JSON.stringify(longBefore).length).toBeGreaterThan(JSON.stringify(before.turns[2]!.reply).length);

    // Prepend an older page so all kept turns shift via movedTurn.
    const page = [row(50, "user", "Older"), row(51, "assistant", "Older reply")];
    const prepended = [...page, ...base];
    const after = minimapTurns(prepended, "more-s", before, { base, rows: prepended, from: 0 });
    expect(plain(after)).toEqual(freshRead(prepended, "more-s"));

    // Expanded reply excerpt still resolves on moved turns and on folded incoming runs.
    const movedLong = after.turns[3]!;
    expect(replyMore(movedLong)).toEqual(longBefore);
    const folded = foldIncoming(after.turns, after.ticks);
    const foldedRun = folded.turns.find((t) => (t.members?.length ?? 0) > 1)!;
    expect(foldedRun).toBeDefined();
    expect(replyMore(foldedRun)).toEqual(longBefore);

    // Streaming more text past the preview on the moved live turn reuses the moved turn object.
    const streamed = [
      ...prepended.slice(0, -1),
      { ...prepended.at(-1)!, version: 2, text: `${longReply} extra tail past preview` },
    ];
    const afterStream = minimapTurns(streamed, "more-s", after, {
      base: prepended,
      rows: streamed,
      from: prepended.length - 1,
    });
    expect(afterStream.turns[3]).toBe(movedLong);
    expect(JSON.stringify(replyMore(afterStream.turns[3]!))).toContain("extra tail past preview");
  });
});

describe("referenceScopes incremental prepends and zero-copy tail overlay", () => {
  test("consecutive older-page prepends match fresh scopes in O(page) reads including leading non-user rows", () => {
    // Base starts with 2 leading assistant rows before its first user prompt.
    let rows = chat(1000, 1030, 3, 2);
    const cache = newReferenceScopeCache();
    referenceScopes(rows, cache);
    const readsAfterInitial = cache.reads;
    expect(readsAfterInitial).toBe(rows.length);

    for (let pageIndex = 1; pageIndex <= 3; pageIndex += 1) {
      const page = chat(1000 - pageIndex * 15, 1000 - (pageIndex - 1) * 15, 3);
      rows = [...page, ...rows];
      const beforeReads = cache.reads;
      const scopeOf = referenceScopes(rows, cache);
      // Only the prepended page (+ at most 1 tail row) was read, never the kept suffix.
      expect(cache.reads - beforeReads).toBeLessThanOrEqual(page.length + 2);

      const freshCache = newReferenceScopeCache();
      const freshOf = referenceScopes(rows, freshCache);
      for (let i = 0; i < rows.length; i += 1) {
        const opener = turnOpener(cache, rows, i);
        const freshOpener = turnOpener(freshCache, rows, i);
        expect(opener).toBe(freshOpener);
        expect(scopeOf(opener).at).toBe(freshOf(freshOpener).at);
        expect(scopeOf(opener).end).toBe(freshOf(freshOpener).end);
      }
    }
  });

  test("older-page prepends with chat evidence preserve exact chronological resolution in WASM", () => {
    resetGithubRefs();
    const base = [
      row(100, "assistant", "leading before prompt"),
      row(101, "user", "Check manaflow-ai/cmux#500"),
      row(102, "assistant", "Looked at #500"),
      row(103, "user", "Follow up"),
      row(104, "assistant", "Still #500"),
    ];
    const cache = newReferenceScopeCache();
    setReferenceChat(cache, "prepend-chat", undefined);
    referenceScopes(base, cache);

    // Prepend an older page that names a DIFFERENT repository for #500.
    const page1 = [row(50, "user", "Earlier in other/repo#500"), row(51, "assistant", "Checking #500 here")];
    const step1 = [...page1, ...base];
    const scope1 = referenceScopes(step1, cache);

    const fresh1Cache = newReferenceScopeCache();
    setReferenceChat(fresh1Cache, "prepend-fresh-1", undefined);
    const fresh1 = referenceScopes(step1, fresh1Cache);

    // Earlier turn (page1 + leading base row) must resolve #500 to other/repo; later turns to manaflow-ai/cmux.
    expect(scope1("user-50").at).toBe(0);
    expect(scope1("user-50").end).toBe(2);
    expect(resolveBare("prepend-chat", 500, scope1("user-50").end)).toBe("other/repo");
    expect(resolveBare("prepend-chat", 500, scope1("user-50").end)).toBe(
      resolveBare("prepend-fresh-1", 500, fresh1("user-50").end),
    );
    expect(resolveBare("prepend-chat", 500, scope1("user-101").end)).toBe("manaflow-ai/cmux");
    expect(resolveBare("prepend-chat", 500, scope1("user-103").end)).toBe("manaflow-ai/cmux");

    // Prepend a second older page with NO repo references at all: shifted rows still must not leak backwards!
    const page2 = [row(10, "user", "Before any repo was named"), row(11, "assistant", "Just #500")];
    const step2 = [...page2, ...step1];
    const scope2 = referenceScopes(step2, cache);
    const fresh2Cache = newReferenceScopeCache();
    setReferenceChat(fresh2Cache, "prepend-fresh-2", undefined);
    const fresh2 = referenceScopes(step2, fresh2Cache);

    expect(scope2("user-10").end).toBe(1);
    expect(resolveBare("prepend-chat", 500, scope2("user-10").end)).toBeUndefined();
    expect(resolveBare("prepend-chat", 500, scope2("user-10").end)).toBe(
      resolveBare("prepend-fresh-2", 500, fresh2("user-10").end),
    );
    expect(resolveBare("prepend-chat", 500, scope2("user-50").end)).toBe("other/repo");
    expect(resolveBare("prepend-chat", 500, scope2("user-101").end)).toBe("manaflow-ai/cmux");
  });

  test("tail user prompt overlay handles multiple tail prompts and rollbacks without mutating kept prefix", () => {
    const base = chat(10, 22, 3);
    const cache = newReferenceScopeCache();
    // Force cache.tail > 1 by mutating the second-to-last row.
    referenceScopes(base, cache);
    const editedAboveLast = [...base.slice(0, -2), row(90, "assistant", "edited"), base.at(-1)!];
    referenceScopes(editedAboveLast, cache);
    expect(cache.tail).toBeGreaterThanOrEqual(2);
    const keptPrefixObj = cache.prefix;

    // Now place two user prompts inside the tail window.
    const u1 = row(91, "user", "Tail prompt 1");
    const u2 = row(92, "user", "Tail prompt 2");
    const withTwoUsers = [...editedAboveLast.slice(0, -2), u1, u2];
    const scopeA = referenceScopes(withTwoUsers, cache);
    expect(cache.prefix).toBe(keptPrefixObj);
    expect(scopeA(u1.id)).toMatchObject({ at: withTwoUsers.length - 2, end: withTwoUsers.length - 2 });
    expect(scopeA(u2.id)).toMatchObject({ at: withTwoUsers.length - 1, end: OPEN });
    expect(turnOpener(cache, withTwoUsers, withTwoUsers.length - 2)).toBe(u1.id);
    expect(turnOpener(cache, withTwoUsers, withTwoUsers.length - 1)).toBe(u2.id);

    // Replace both tail user prompts with assistant rows: prior turn re-opens to OPEN.
    const priorUser = editedAboveLast.filter((r) => r.kind === "user").at(-1)!;
    const withoutTailUsers = [...editedAboveLast.slice(0, -2), row(93, "assistant", "a1"), row(94, "assistant", "a2")];
    const scopeB = referenceScopes(withoutTailUsers, cache);
    expect(cache.prefix).toBe(keptPrefixObj);
    expect(scopeB(priorUser.id).end).toBe(OPEN);
    expect(turnOpener(cache, withoutTailUsers, withoutTailUsers.length - 1)).toBe(priorUser.id);
  });

  test("older-page prepend with empty prefix observations still resets stranded volatile-tail observations in WASM", () => {
    resetGithubRefs();
    // Prefix row (index 0) names NO repo; only the volatile tail row (index 1) names manaflow-ai/cmux#500.
    const base = [row(100, "user", "Check this out"), row(101, "assistant", "See manaflow-ai/cmux#500")];
    const cache = newReferenceScopeCache();
    setReferenceChat(cache, "tail-only-prepend-chat", undefined);
    referenceScopes(base, cache);
    expect(cache.observed).toEqual([]);

    // Prepend an older page that also names NO repos: both pageObserved and prevObserved are empty.
    // The earlier turn ends at index 1 (where the tail row used to sit) and must NOT resolve #500.
    const page = [row(50, "user", "Earlier turn"), row(51, "assistant", "Just #500 before any repo was named")];
    const combined = [...page, ...base];
    const scopeOf = referenceScopes(combined, cache);

    const freshCache = newReferenceScopeCache();
    setReferenceChat(freshCache, "tail-only-prepend-fresh", undefined);
    const freshOf = referenceScopes(combined, freshCache);

    expect(scopeOf("user-50").end).toBe(1);
    expect(resolveBare("tail-only-prepend-chat", 500, scopeOf("user-50").end)).toBeUndefined();
    expect(resolveBare("tail-only-prepend-chat", 500, scopeOf("user-50").end)).toBe(
      resolveBare("tail-only-prepend-fresh", 500, freshOf("user-50").end),
    );
    expect(resolveBare("tail-only-prepend-chat", 500, scopeOf("user-100").end)).toBe("manaflow-ai/cmux");
  });
});
