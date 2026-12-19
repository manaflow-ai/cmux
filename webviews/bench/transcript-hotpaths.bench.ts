/// <reference types="bun" />
// l10n-allow-file: bench output labels, not shipped UI.
//
// Deterministic pure-Bun micro-suite measuring hot-path transcript operations across a 200-turn
// (2,000-row) chat:
//   1. same_list.unchanged.n2000        sameList(rows, rows) on unchanged props (typing / idle renders)
//   2. same_list.tail_stream.n2000      sameList(prev, next) when only the tail row updates
//   3. ref_scopes.tail_ref.n2000        referenceScopes() per streaming chunk when tail mentions #N / github.com
//   4. silent_split.stream.n2000        splitSilentTurns() + downstream keptPrefix() on a chat with silent turns
//   5. waiting_rows.stream.n2000        withWaitingRows() + downstream keptPrefix() while messages wait
//   6. markdown_parse.200_replies       parseMarkdown(reply, { messageAt }) across 200 realistic replies
//   7. inline_render.200_replies        renderInline(paragraph) across 200 realistic replies
//
// Run on the fleet:
//   cd webviews && cmux-ci test -- "bun bench/transcript-hotpaths.bench.ts"

import { renderInline } from "../src/agent-session/acpmux/conversation/inlineMarkdown";
import { parseMarkdown } from "../src/agent-session/acpmux/conversation/markdownModel";
import { newReferenceScopeCache, referenceScopes } from "../src/agent-session/acpmux/conversation/bareReferences";
import { withWaitingRows } from "../src/agent-session/acpmux/conversation/pendingMessages";
import { keptPrefix, noteKeptPrefix, prefixWalks } from "../src/agent-session/acpmux/conversation/prefixFlatMap";
import { splitSilentTurns } from "../src/agent-session/acpmux/conversation/silentTurns";
import { BACKGROUND_TURN } from "../src/agent-session/acpmux/conversation/backgroundTurns";
import { LIVE_THINKING } from "../src/agent-session/acpmux/conversation/turns";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { sameList } from "../src/agent-session/acpmux/transcript/references";
import { perfRow } from "./perfRow";

const TURNS = 200;
const ROWS = 2_000;
const MESSAGE_AT = Date.UTC(2026, 11, 18, 18, 30, 0);

const quantile = (sorted: readonly number[], q: number) =>
  sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))]!;

function summarize(name: string, samples: number[], extra = "") {
  const sorted = [...samples].sort((a, b) => a - b);
  const p50 = quantile(sorted, 0.5);
  const p95 = quantile(sorted, 0.95);
  const ops = p50 > 0 ? Math.round(1000 / p50) : 0;
  console.log(
    `${name.padEnd(32)} p50=${p50.toFixed(4)} ms  p95=${p95.toFixed(4)} ms  ops/s=${String(ops).padStart(7)}${extra ? `  ${extra}` : ""}`,
  );
  perfRow({ name: `transcript_hotpaths.${name}`, p50, p95, unit: "ms" });
  return { p50, p95 };
}

function buildLongChat(turns = TURNS): AcpmuxRow[] {
  const rows: AcpmuxRow[] = [];
  let at = MESSAGE_AT - turns * 60_000;
  let seq = 1;
  for (let t = 0; t < turns; t += 1) {
    // Include periodic silent background turns (common in active chats with background tasks/hooks).
    if (t > 0 && t % 20 === 0) {
      const bgId = `bg-${t}`;
      rows.push({
        id: `bg-row-${t}`,
        kind: BACKGROUND_TURN,
        version: 1,
        at: (at += 100),
        background: { id: bgId, trigger: "task", running: false, quiet: true },
      });
      rows.push({
        id: `bg-act-${t}`,
        kind: "activity",
        version: 1,
        at: (at += 100),
        inBackground: bgId,
        items: [
          {
            kind: "tool",
            text: "Read file",
            status: "done",
            tool: { id: `bg-tool-${t}`, title: "Read file", status: "done" },
          },
        ],
      });
    }
    rows.push({
      id: `user-${t}`,
      kind: "user",
      version: 1,
      at: (at += 1_000),
      text: `Turn ${t}: Please inspect the transcript rendering path for PR manaflow-ai/cmux#${80_000 + t}.`,
    });
    // 8 rows per turn (activity + assistant) -> ~2,000 rows for 200 turns
    for (let step = 0; step < 7; step += 1) {
      rows.push({
        id: `act-${t}-${step}`,
        kind: "activity",
        version: 1,
        at: (at += 500),
        items: [
          {
            kind: "tool",
            text: "Read file",
            status: "done",
            tool: { id: `tool-${seq++}`, title: `Read file ${step}`, kind: "read", status: "completed", exitCode: 0 },
          },
        ],
      });
    }
    rows.push({
      id: `asst-${t}`,
      kind: "assistant",
      version: 1,
      at: (at += 1_000),
      text: `The audit for turn ${t} finished cleanly. This paragraph summarizes the changes across the virtualizer and markdown layers without mentioning any clock time.`,
    });
    rows.push({
      id: `sum-${t}`,
      kind: "turnSummary",
      version: 1,
      at: (at += 500),
      status: "completed",
      durationMs: 4_500,
    });
  }
  return rows.slice(0, ROWS);
}

// 1. sameList(rows, rows): called on every VirtualTranscript render (e.g. composer typing, hover, timer ticks)
function benchSameListUnchanged(base: AcpmuxRow[]) {
  const ROUNDS = 400;
  const BATCH = 20;
  for (let i = 0; i < 40; i += 1) sameList(base, base);
  const samples: number[] = [];
  let sink = 0;
  for (let r = 0; r < ROUNDS; r += 1) {
    const t0 = performance.now();
    for (let b = 0; b < BATCH; b += 1) sink += sameList(base, base) ? 1 : 0;
    samples.push((performance.now() - t0) / BATCH);
  }
  return summarize("same_list.unchanged.n2000", samples, `sink=${sink}`);
}

// 2. sameList(prev, next) on tail-only streaming updates (with noteKeptPrefix as OrderedRows/turnViewFrom sets)
function benchSameListTailStream(base: AcpmuxRow[]) {
  const ROUNDS = 300;
  const pairs: Array<[AcpmuxRow[], AcpmuxRow[]]> = [];
  let prev = base.slice();
  for (let i = 0; i < ROUNDS; i += 1) {
    const next = prev.slice();
    const tail = next[next.length - 1]!;
    next[next.length - 1] = { ...tail, version: tail.version + 1, text: `Streaming chunk ${i} words` };
    noteKeptPrefix(next, prev, prev.length - 1, true);
    pairs.push([prev, next]);
    prev = next;
  }
  for (let i = 0; i < 30; i += 1) sameList(pairs[i]![0], pairs[i]![1]);
  const samples: number[] = [];
  let sink = 0;
  for (let i = 30; i < ROUNDS; i += 1) {
    const [a, b] = pairs[i]!;
    const t0 = performance.now();
    sink += sameList(a, b) ? 1 : 0;
    samples.push(performance.now() - t0);
  }
  return summarize("same_list.tail_stream.n2000", samples, `sink=${sink}`);
}

// 3. referenceScopes() per streaming chunk when the tail assistant reply mentions #N / github.com
function benchReferenceScopesTailRef(base: AcpmuxRow[]) {
  const ROUNDS = 250;
  const prompt: AcpmuxRow = { id: "live-prompt", kind: "user", version: 1, at: MESSAGE_AT + 1, text: "Check #86737" };
  const snaps: AcpmuxRow[][] = [];
  let prev = [
    ...base,
    prompt,
    { id: "live-reply", kind: "assistant" as const, version: 1, at: MESSAGE_AT + 2, text: "Looking at #86737: " },
  ];
  snaps.push(prev);
  for (let i = 1; i < ROUNDS; i += 1) {
    const next = prev.slice();
    next[next.length - 1] = {
      id: "live-reply",
      kind: "assistant",
      version: i + 1,
      at: MESSAGE_AT + 2,
      text: `Looking at #86737 and https://github.com/manaflow-ai/cmux/pull/86737 chunk ${i}`,
    };
    noteKeptPrefix(next, prev, prev.length - 1, true);
    snaps.push(next);
    prev = next;
  }
  const cache = newReferenceScopeCache();
  for (let i = 0; i < 40; i += 1) referenceScopes(snaps[i]!, cache)(prompt.id);
  const walksBefore = prefixWalks.rows;
  const samples: number[] = [];
  let sink = 0;
  for (let i = 40; i < ROUNDS; i += 1) {
    const t0 = performance.now();
    const scope = referenceScopes(snaps[i]!, cache)(prompt.id);
    samples.push(performance.now() - t0);
    sink += scope.at;
  }
  const walks = prefixWalks.rows - walksBefore;
  return summarize("ref_scopes.tail_ref.n2000", samples, `walks=${walks} sink=${sink}`);
}

// 4. splitSilentTurns() + downstream keptPrefix() on a 2,000-row chat containing silent turns
function benchSplitSilentTurnsStream(base: AcpmuxRow[]) {
  const ROUNDS = 250;
  const snaps: AcpmuxRow[][] = [];
  let prev = [
    ...base,
    { id: "live-p", kind: "user" as const, version: 1, at: MESSAGE_AT + 10, text: "Go" },
    { id: "live-r", kind: "assistant" as const, version: 1, at: MESSAGE_AT + 11, text: "Start" },
  ];
  snaps.push(prev);
  for (let i = 1; i < ROUNDS; i += 1) {
    const next = prev.slice();
    next[next.length - 1] = {
      id: "live-r",
      kind: "assistant",
      version: i + 1,
      at: MESSAGE_AT + 11,
      text: `Streaming update ${i}`,
    };
    noteKeptPrefix(next, prev, prev.length - 1, true);
    snaps.push(next);
    prev = next;
  }
  let prevOut = splitSilentTurns(snaps[0]!, true).rows;
  for (let i = 1; i < 40; i += 1) prevOut = splitSilentTurns(snaps[i]!, true).rows;
  const walksBefore = prefixWalks.rows;
  const samples: number[] = [];
  let sink = 0;
  for (let i = 40; i < ROUNDS; i += 1) {
    const t0 = performance.now();
    const out = splitSilentTurns(snaps[i]!, true).rows;
    const kept = keptPrefix(prevOut, out);
    samples.push(performance.now() - t0);
    prevOut = out;
    sink += kept;
  }
  const walks = prefixWalks.rows - walksBefore;
  return summarize("silent_split.stream.n2000", samples, `walks=${walks} sink=${sink}`);
}

// 5. withWaitingRows() + downstream keptPrefix() while messages wait during streaming
function benchWithWaitingRowsStream(base: AcpmuxRow[]) {
  const ROUNDS = 250;
  const liveLine: AcpmuxRow = {
    id: LIVE_THINKING,
    kind: "thinking",
    below: true,
    version: 1,
    at: MESSAGE_AT + 20,
    text: "Working...",
  };
  const waiting: AcpmuxRow[] = [
    { id: "pending-messages", kind: "pendingMessages", version: 1, at: MESSAGE_AT + 21, text: "1 waiting" },
  ];
  const snaps: AcpmuxRow[][] = [];
  let prev = [
    ...base,
    { id: "live-a", kind: "assistant" as const, version: 1, at: MESSAGE_AT + 19, text: "Chunk 0" },
    liveLine,
  ];
  snaps.push(prev);
  for (let i = 1; i < ROUNDS; i += 1) {
    const next = prev.slice();
    next[next.length - 2] = {
      id: "live-a",
      kind: "assistant",
      version: i + 1,
      at: MESSAGE_AT + 19,
      text: `Chunk ${i}`,
    };
    noteKeptPrefix(next, prev, prev.length - 2, true);
    snaps.push(next);
    prev = next;
  }
  let prevOut = withWaitingRows(snaps[0]!, waiting);
  for (let i = 1; i < 40; i += 1) prevOut = withWaitingRows(snaps[i]!, waiting);
  const walksBefore = prefixWalks.rows;
  const samples: number[] = [];
  let sink = 0;
  for (let i = 40; i < ROUNDS; i += 1) {
    const t0 = performance.now();
    const out = withWaitingRows(snaps[i]!, waiting);
    const kept = keptPrefix(prevOut, out);
    samples.push(performance.now() - t0);
    prevOut = out;
    sink += kept;
  }
  const walks = prefixWalks.rows - walksBefore;
  return summarize("waiting_rows.stream.n2000", samples, `walks=${walks} sink=${sink}`);
}

const REPLIES: string[] = Array.from({ length: TURNS }, (_, i) =>
  i % 10 === 0
    ? `The deploy finished at 14:30 UTC after verifying build steps.\n\n- This change updates \`VirtualTranscript.tsx\` and \`turns.ts\`.\n- Note: zero regressions observed across all **200** turns.\n- Tested commit deadbee and verified PR #${86000 + i}.`
    : `### Summary for turn ${i}\n\nThe implementation keeps the virtualized list stable while streaming tokens. This ensures that opening long conversations and scrolling at 120fps stay fast.\n\n- Updated **layout calculation** and verified \`rowFrames.tsx\` caching.\n- Note: checked edge cases around collapsed folds, queued messages, and *nested emphasis*.\n- Todo: run the verification suite before opening the pull request.`,
);

// 6. parseMarkdown(reply, { messageAt }) across 200 realistic replies
function benchParseMarkdown200() {
  const ROUNDS = 30;
  for (let w = 0; w < 5; w += 1) for (const reply of REPLIES) parseMarkdown(reply, { messageAt: MESSAGE_AT });
  const samples: number[] = [];
  let sink = 0;
  for (let r = 0; r < ROUNDS; r += 1) {
    const t0 = performance.now();
    for (const reply of REPLIES) sink += parseMarkdown(reply, { messageAt: MESSAGE_AT }).length;
    samples.push(performance.now() - t0);
  }
  return summarize("markdown_parse.200_replies", samples, `sink=${sink}`);
}

// 7. renderInline(paragraph) across 200 realistic replies (all parsed paragraphs & list items)
function benchRenderInline200() {
  const lines: string[] = [];
  for (const reply of REPLIES) {
    for (const block of parseMarkdown(reply, { messageAt: MESSAGE_AT })) {
      if (block.type === "paragraph" || block.type === "heading") lines.push(block.text);
      else if (block.type === "list") for (const item of block.items) lines.push(item.text);
    }
  }
  const opts = { githubRepository: "manaflow-ai/cmux" } as const;
  const ROUNDS = 25;
  for (let w = 0; w < 3; w += 1) for (const line of lines) void renderInline(line, opts).length;
  const samples: number[] = [];
  let sink = 0;
  for (let r = 0; r < ROUNDS; r += 1) {
    const t0 = performance.now();
    for (const line of lines) sink += renderInline(line, opts).length;
    samples.push(performance.now() - t0);
  }
  return summarize("inline_render.200_replies", samples, `lines=${lines.length} sink=${sink}`);
}

const base = buildLongChat(TURNS);
benchSameListUnchanged(base);
benchSameListTailStream(base);
benchReferenceScopesTailRef(base);
benchSplitSilentTurnsStream(base);
benchWithWaitingRowsStream(base);
benchParseMarkdown200();
benchRenderInline200();
