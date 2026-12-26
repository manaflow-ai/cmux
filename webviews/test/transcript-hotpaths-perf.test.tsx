// l10n-allow-file: test fixtures, not shipped UI.
import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { bareFileNames } from "../src/agent-session/acpmux/chips/replyFolders";
import { BACKGROUND_TURN } from "../src/agent-session/acpmux/conversation/backgroundTurns";
import { newReferenceScopeCache, referenceScopes } from "../src/agent-session/acpmux/conversation/bareReferences";
import { renderInline } from "../src/agent-session/acpmux/conversation/inlineMarkdown";
import { withWaitingRows } from "../src/agent-session/acpmux/conversation/pendingMessages";
import { keptPrefix, noteKeptPrefix, prefixWalks } from "../src/agent-session/acpmux/conversation/prefixFlatMap";
import { proseIds } from "../src/agent-session/acpmux/conversation/proseIds";
import { splitSilentTurns, splitSilentTurnsFull } from "../src/agent-session/acpmux/conversation/silentTurns";
import { softBreakNodes, softBreaks } from "../src/agent-session/acpmux/conversation/softBreaksModel";
import { decorateTimes, hasTimeToken, splitTimeTokens } from "../src/agent-session/acpmux/conversation/timeHoverModel";
import { LIVE_THINKING } from "../src/agent-session/acpmux/conversation/turns";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { sameList } from "../src/agent-session/acpmux/transcript/references";
import { commitReferences } from "../src/githubReferences";

const MESSAGE_AT = Date.UTC(2026, 11, 18, 18, 30, 0);

function makeRows(count: number): AcpmuxRow[] {
  return Array.from({ length: count }, (_, i) => ({
    id: `row-${i}`,
    kind: i % 2 === 0 ? "user" : "assistant",
    version: 1,
    at: MESSAGE_AT + i * 1_000,
    text: i % 2 === 0 ? `Prompt ${i}` : `Reply ${i}`,
  }));
}

test("sameList handles identical refs, tail changes, mid-list changes, and cloned live rows in O(1)", () => {
  const base = makeRows(400);
  expect(sameList([], [])).toBe(true);
  expect(sameList(base, base)).toBe(true);

  const tailChanged = base.slice();
  tailChanged[399] = { ...tailChanged[399]!, version: 2, text: "Updated tail" };
  noteKeptPrefix(tailChanged, base, 399, true);
  const walksTail = prefixWalks.rows;
  expect(sameList(base, tailChanged)).toBe(false);
  expect(prefixWalks.rows - walksTail).toBe(0);

  const tailClonedSame = base.slice();
  tailClonedSame[399] = { ...tailClonedSame[399]! };
  noteKeptPrefix(tailClonedSame, base, 399, true);
  const walksClone = prefixWalks.rows;
  expect(sameList(base, tailClonedSame)).toBe(true);
  expect(prefixWalks.rows - walksClone).toBe(0);

  const midChanged = base.slice();
  midChanged[150] = { ...midChanged[150]!, version: 2 };
  noteKeptPrefix(midChanged, base, 150, true);
  expect(sameList(base, midChanged)).toBe(false);
  expect(sameList(base, base.slice(0, 399))).toBe(false);
});

test("referenceScopes stays O(1) on noted prefix and preserves exact turn boundaries when tail has refs or user prompts", () => {
  const base = makeRows(300);
  const prompt: AcpmuxRow = { id: "live-u", kind: "user", version: 1, at: MESSAGE_AT + 400_000, text: "Check #86737" };
  const reply1: AcpmuxRow = {
    id: "live-a",
    kind: "assistant",
    version: 1,
    at: MESSAGE_AT + 401_000,
    text: "Checking #86737 and https://github.com/manaflow-ai/cmux/pull/86737",
  };
  const snap1 = [...base, prompt, reply1];
  const cache = newReferenceScopeCache();
  const s1 = referenceScopes(snap1, cache)(prompt.id);
  expect(s1.at).toBe(300);

  const snap2 = snap1.slice();
  snap2[snap2.length - 1] = { ...reply1, version: 2, text: `${reply1.text} more` };
  noteKeptPrefix(snap2, snap1, snap1.length - 1, true);
  const walksBefore = prefixWalks.rows;
  const s2 = referenceScopes(snap2, cache)(prompt.id);
  expect(prefixWalks.rows - walksBefore).toBe(0);
  expect(s2.at).toBe(300);

  // When a new user prompt arrives at the tail, the kept reading must not be mutated in place
  // if that tail row is later replaced.
  const nextPrompt: AcpmuxRow = { id: "live-u2", kind: "user", version: 1, at: MESSAGE_AT + 402_000, text: "Next" };
  const snap3 = [...snap2, nextPrompt];
  noteKeptPrefix(snap3, snap2, snap2.length, true);
  const scopeFn3 = referenceScopes(snap3, cache);
  expect(scopeFn3(prompt.id).end).toBe(snap3.length - 2);
  expect(scopeFn3(nextPrompt.id).at).toBe(snap3.length - 1);

  // Replacing the tail user prompt with an assistant row restores the open end of `prompt`.
  const snap4 = [
    ...snap2,
    { id: "live-a2", kind: "assistant" as const, version: 1, at: MESSAGE_AT + 403_000, text: "ok" },
  ];
  noteKeptPrefix(snap4, snap3, snap2.length, true);
  const scopeFn4 = referenceScopes(snap4, cache);
  expect(scopeFn4(prompt.id).at).toBe(300);
  expect(scopeFn4(prompt.id).end).toBeGreaterThan(snap4.length);
});

test("splitSilentTurns propagates noteKeptPrefix with zero downstream walks and matches splitSilentTurnsFull", () => {
  const rows: AcpmuxRow[] = [];
  for (let i = 0; i < 60; i += 1) {
    if (i > 0 && i % 15 === 0) {
      const bgId = `bg-${i}`;
      rows.push({
        id: `bg-row-${i}`,
        kind: BACKGROUND_TURN,
        version: 1,
        at: MESSAGE_AT + i * 1_000,
        background: { id: bgId, trigger: "task", running: false, quiet: true },
      });
      rows.push({
        id: `bg-act-${i}`,
        kind: "activity",
        version: 1,
        at: MESSAGE_AT + i * 1_000 + 100,
        inBackground: bgId,
        items: [{ kind: "tool", text: "Read", status: "done", tool: { id: `bt-${i}`, title: "Read", status: "done" } }],
      });
    }
    rows.push({ id: `u-${i}`, kind: "user", version: 1, at: MESSAGE_AT + i * 1_000 + 200, text: `Turn ${i}` });
    rows.push({ id: `a-${i}`, kind: "assistant", version: 1, at: MESSAGE_AT + i * 1_000 + 300, text: `Reply ${i}` });
  }
  const snap1 = [
    ...rows,
    { id: "u-live", kind: "user" as const, version: 1, at: MESSAGE_AT + 90_000, text: "Stream" },
    { id: "a-live", kind: "assistant" as const, version: 1, at: MESSAGE_AT + 90_100, text: "Chunk 1" },
  ];
  const out1 = splitSilentTurns(snap1, true);
  expect(out1.silent.length).toBe(3);
  expect(out1).toEqual(splitSilentTurnsFull(snap1, true));

  const snap2 = snap1.slice();
  snap2[snap2.length - 1] = { ...snap2[snap2.length - 1]!, version: 2, text: "Chunk 2" };
  noteKeptPrefix(snap2, snap1, snap1.length - 1, true);

  const walksBefore = prefixWalks.rows;
  const out2 = splitSilentTurns(snap2, true);
  const kept = keptPrefix(out1.rows, out2.rows);
  expect(prefixWalks.rows - walksBefore).toBe(0);
  expect(kept).toBe(out1.rows.length - 1);
  expect(out2).toEqual(splitSilentTurnsFull(snap2, true));
  // Calling with the exact same reference reuses the cached split.
  expect(splitSilentTurns(snap2, true)).toBe(out2);
});

test("withWaitingRows propagates noteKeptPrefix across interleaved call sites with zero walks", () => {
  const base = makeRows(200);
  const liveLine: AcpmuxRow = {
    id: LIVE_THINKING,
    kind: "thinking",
    below: true,
    version: 1,
    at: MESSAGE_AT + 500_000,
    text: "Working",
  };
  const waitingA: AcpmuxRow[] = [
    { id: "pending-messages", kind: "pendingMessages", version: 1, at: MESSAGE_AT + 500_001, text: "1" },
  ];
  const waitingB: AcpmuxRow[] = [
    { id: "queued-prompts", kind: "queuedPrompts", version: 1, at: MESSAGE_AT + 500_002, text: "1" },
  ];

  const snap1 = [...base, liveLine];
  const transcript1 = withWaitingRows(snap1, waitingA);
  const queued1 = withWaitingRows(transcript1, waitingB);
  expect(transcript1.at(-1)).toBe(liveLine);
  expect(transcript1.at(-2)).toBe(waitingA[0]);
  expect(queued1.at(-1)).toBe(liveLine);
  expect(queued1.at(-2)).toBe(waitingB[0]);

  const snap2 = snap1.slice();
  snap2[snap2.length - 2] = { ...snap2[snap2.length - 2]!, version: 2, text: "Streamed chunk" };
  noteKeptPrefix(snap2, snap1, snap1.length - 2, true);

  const walksBefore = prefixWalks.rows;
  const transcript2 = withWaitingRows(snap2, waitingA);
  const queued2 = withWaitingRows(transcript2, waitingB);
  expect(keptPrefix(transcript1, transcript2)).toBe(snap1.length - 2);
  expect(keptPrefix(queued1, queued2)).toBe(snap1.length - 2);
  expect(prefixWalks.rows - walksBefore).toBe(0);
});

test("decorateTimes and splitTimeTokens preserve all time formats while skipping ordinary prose", () => {
  const plain = "The quick brown fox checked TypeScript, Zero regressions, and Note: all tests pass.";
  expect(decorateTimes(plain, MESSAGE_AT)).toBe(plain);
  expect(hasTimeToken(plain)).toBe(false);
  expect(splitTimeTokens(plain)).toEqual([plain]);

  const samples = [
    "Deployed at 2026-12-18T14:30:00Z cleanly.",
    "Meeting at 9pm tonight and 9:30 a.m. tomorrow.",
    "Window from 23:55 and 01:28 UTC completed.",
    "Check `14:30 UTC` in code, then 14:30 UTC in prose.",
    "Starts at 3:22 UTC on Nov 7, 2026 at 3:22 PM.",
  ];
  for (const sample of samples) {
    const decorated = decorateTimes(sample, MESSAGE_AT);
    expect(hasTimeToken(decorated)).toBe(true);
    const parts = splitTimeTokens(decorated);
    expect(parts.some((p) => typeof p !== "string")).toBe(true);
    // Code span in sample 4 must stay literal.
    if (sample.includes("`14:30 UTC`")) expect(decorated).toContain("`14:30 UTC`");
  }
});

test("renderInline, commitReferences, proseIds, bareFileNames, and softBreaks preserve exact output", () => {
  // Plain prose without markdown syntax renders identically through fast path.
  const plainHtml = renderToStaticMarkup(
    <>
      {renderInline("The virtualized transcript keeps scrolling smooth at 120fps.", {
        githubRepository: "manaflow-ai/cmux",
      })}
    </>,
  );
  expect(plainHtml).toBe("The virtualized transcript keeps scrolling smooth at 120fps.");

  // Inline markdown + commit SHA + PR ref + nested emphasis still render accurately.
  const richHtml = renderToStaticMarkup(
    <>
      {renderInline("Fixed **nested *emphasis*** in `turns.ts` (commit abc1234, PR #86737).", {
        githubRepository: "manaflow-ai/cmux",
      })}
    </>,
  );
  expect(richHtml).toContain("<strong>");
  expect(richHtml).toContain("<em>emphasis</em>");
  expect(richHtml).toContain("turns.ts");
  expect(richHtml).toContain("abc1234");
  expect(richHtml).toContain("#86737");

  // commitReferences edge cases: short text, missing repo without @, repo@sha without default repo, valid sha.
  expect(commitReferences("abc123", "manaflow-ai/cmux")).toEqual([]);
  expect(commitReferences("No commit shas here at all.", "manaflow-ai/cmux")).toEqual([]);
  expect(commitReferences("bare abc1234 without repo")).toEqual([]);
  expect(commitReferences("see manaflow-ai/cmux@abc1234 now").map((c) => c.sha)).toEqual(["abc1234"]);
  expect(commitReferences("commit abc1234", "manaflow-ai/cmux").map((c) => c.sha)).toEqual(["abc1234"]);

  // proseIds returns empty for ordinary prose and finds references + commits when present.
  expect(proseIds("The audit finished cleanly without any ids.", { repository: "manaflow-ai/cmux" })).toEqual([]);
  expect(proseIds("Landed abc1234 for #86737", { repository: "manaflow-ai/cmux" }).map((id) => id.kind)).toEqual([
    "commit",
    "reference",
  ]);

  // bareFileNames skips sentence-ending periods and still finds real filenames.
  expect(bareFileNames("Finished cleanly. Next step works. Version 1.2.3.")).toEqual([]);
  expect(bareFileNames("Check VirtualTranscript.tsx and turns.ts please.").map((f) => f.name)).toEqual([
    "VirtualTranscript.tsx",
    "turns.ts",
  ]);

  // softBreaks / softBreakNodes skip normal prose and still insert <wbr> into long tokens.
  const normal = ["This sentence has only short words and never needs soft breaks."];
  expect(softBreaks(normal[0]!, "k")).toEqual(normal);
  expect(softBreakNodes(normal, "k")).toBe(normal);
  const longPath = "webviews/src/agent-session/acpmux/VirtualTranscript.tsx";
  expect(softBreaks(longPath, "k").length).toBeGreaterThan(1);
  expect(softBreakNodes([longPath], "k").length).toBeGreaterThan(1);
});
