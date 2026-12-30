/// <reference types="bun" />
// l10n-allow-file: bench output labels, not shipped UI.
//
// Deterministic pure-Bun micro-suite measuring Wave 27A streaming Markdown hot paths:
//   1. safe_tail.streaming_prose   safeTail() across 160 streaming prose/emphasis/math/link tails
//   2. safe_tail.fence_and_table   safeTail() across 120 streaming code-fence, table, and display-math tails
//   3. incremental.last_boundary   lastBlockBoundary() across 80 multi-block replies (100-320 lines each)
//   4. incremental.fence_lines     fenceLines() across 120 multi-fence replies
//   5. incremental.stream_replay   IncrementalMarkdown.advance() token-by-token streaming replay (list/table/code/prose)
//   6. fence_rule.step_lines       fenceStep() across 6,000 lines (code, 3/4-tick fences, inline ticks)
//   7. prompt_md.detect_cold       isPromptMarkdown() across 240 cold unique prompts (plain prose, 8KB-32KB pastes, CRLF, MD)
//   8. prompt_md.detect_warm       isPromptMarkdown() across 240 warm settled prompts (re-render / scroll)
//   9. markdown_cut.blocks_words   wholeBlocksBefore/After, plainWords, shownOfCut, isCappedPreview across 180 capped cards
//  10. math_delim.normalize        normalizeMath() across 120 multi-line replies with display brackets, fences, and prose
//
// Run on the CI fleet:
//   cd webviews && cmux-ci test -- "bun bench/streaming-markdown-hotpaths.bench.ts"
// Or pass a source root for exact before/after A/B on the same host:
//   bun bench/streaming-markdown-hotpaths.bench.ts [SRC_ROOT]

import { resolve } from "node:path";

const srcRoot = resolve(process.argv[2] ?? `${import.meta.dir}/../src`);
const safeTailMod = await import(`${srcRoot}/agent-session/acpmux/conversation/safeTail.ts`);
const incMod = await import(`${srcRoot}/agent-session/acpmux/conversation/incrementalMarkdown.ts`);
const fenceMod = await import(`${srcRoot}/agent-session/acpmux/conversation/fenceRule.ts`);
const promptMod = await import(`${srcRoot}/agent-session/acpmux/conversation/promptMarkdown.ts`);
const cutMod = await import(`${srcRoot}/agent-session/acpmux/conversation/markdownCut.ts`);
const mathMod = await import(`${srcRoot}/agent-session/acpmux/conversation/mathDelimiters.ts`);

const { safeTail } = safeTailMod;
const { IncrementalMarkdown, lastBlockBoundary, fenceLines } = incMod;
const { fenceStep } = fenceMod;
const { isPromptMarkdown } = promptMod;
const { isCappedPreview, wholeBlocksBefore, wholeBlocksAfter, plainWords, shownOfCut } = cutMod;
const { normalizeMath } = mathMod;

function hashStr(h: number, s: string | undefined): number {
  if (!s) return h;
  let acc = h;
  for (let i = 0; i < s.length; i += 1) {
    acc = Math.imul(acc ^ s.charCodeAt(i), 16777619) >>> 0;
  }
  return acc;
}

function hashNum(h: number, n: number): number {
  return Math.imul(h ^ (n | 0), 16777619) >>> 0;
}

function median(values: readonly number[]): number {
  const sorted = [...values].sort((a, b) => a - b);
  const mid = sorted.length >> 1;
  return sorted.length % 2 === 1 ? sorted[mid]! : (sorted[mid - 1]! + sorted[mid]!) / 2;
}

const WARMUP = 3;
const ROUNDS = Number(process.env.ROUNDS ?? 12);
const TOTAL_ROUNDS = WARMUP + ROUNDS;

type BenchResult = {
  name: string;
  medianMs: number;
  minMs: number;
  maxMs: number;
  checksum: number;
};

function bench(name: string, rounds: number, run: (round: number) => number, verify: () => number): BenchResult {
  const checksum = verify();
  let sink = 0;
  for (let w = 0; w < WARMUP; w += 1) sink ^= run(w);
  const times: number[] = [];
  for (let r = 0; r < rounds; r += 1) {
    const t0 = performance.now();
    sink ^= run(WARMUP + r);
    times.push(performance.now() - t0);
  }
  if (sink === 0xdeadbeef) console.log("");
  const med = median(times);
  const min = Math.min(...times);
  const max = Math.max(...times);
  console.log(`${name.padEnd(30)} median=${med.toFixed(3)}ms  min=${min.toFixed(3)}ms  checksum=${checksum}`);
  return {
    name,
    medianMs: Number(med.toFixed(4)),
    minMs: Number(min.toFixed(4)),
    maxMs: Number(max.toFixed(4)),
    checksum,
  };
}

// ---------------------------------------------------------------------------
// 1 & 2. safeTail fixtures (realistic streaming tails: 60-200 lines)
// ---------------------------------------------------------------------------
function makeProseTail(seed: number): string {
  const lines: string[] = [];
  for (let i = 0; i < 60 + (seed % 80); i += 1) {
    lines.push(
      `- Item ${i}: check **module_${seed}_${i}** in \`src/path_${i}/file.ts\` with [docs](https://example.com/${seed}/${i}) and $x_${i} + y_${i}$ plus snake_case_var`,
    );
  }
  const endings = [
    "Here is **streaming bold text with `code` and [link](https://ex.com/a) and *open italic",
    "Compute $x^2 + y^2 = z^2$ and then $a_1 + b_",
    "Check the [pending link](https://example.com/path/to/doc",
    "Line ending with partial break <br",
    "Use `inline code` and **closed bold** and _open underscore_ plus _still open",
    "Regular plain line without special markers at the end of a long list item",
    "Price is $5.00 and \\(a + b\\) plus \\(c + d",
    "Trailing marker line\n---",
  ];
  lines.push(endings[seed % endings.length]!);
  return lines.join("\n");
}

const proseTails = Array.from({ length: 160 }, (_, i) => makeProseTail(i));

function makeFenceTableTail(seed: number): string {
  const kind = seed % 4;
  if (kind === 0) {
    // Open 3-backtick code fence with 100+ lines and partial closing fence
    const body = Array.from({ length: 100 + (seed % 60) }, (_, i) => `  const v${i} = compute(${seed}, ${i});`).join(
      "\n",
    );
    return `Here is the implementation:\n\n\`\`\`ts\n${body}\n${seed % 2 === 0 ? "  ``" : "  return v0;"}`;
  }
  if (kind === 1) {
    // Open 4-backtick fence quoting 3-backtick fences
    const body = Array.from({ length: 60 }, (_, i) =>
      i % 15 === 0 ? "```ts\nconst x = 1;\n```" : `line ${i} of doc`,
    ).join("\n");
    return `Example:\n\n\`\`\`\`md\n${body}\n${seed % 2 === 0 ? "```" : "still writing"}`;
  }
  if (kind === 2) {
    // Streaming table with 80 rows
    const rows = Array.from({ length: 80 }, (_, i) => `| file_${seed}_${i}.ts | ${i * 12} | pass |`).join("\n");
    const trail = seed % 3 === 0 ? "| partial_row | 42" : seed % 3 === 1 ? "|---" : "Summary text after **bold";
    return `| File | Lines | Status |\n|:---|---:|:---|\n${rows}\n${trail}`;
  }
  // Display math block
  const prefix = Array.from({ length: 50 }, (_, i) => `Paragraph line ${i} discussing theorem ${seed}.`).join("\n");
  return seed % 2 === 0
    ? `${prefix}\n\n$$\n\\sum_{i=1}^{n} x_i = \\frac{n(n+1)}{2}\nstill typing`
    : `${prefix}\n\n\\[\n\\int_0^\\infty e^{-x^2} dx\n\\]`;
}

const fenceTableTails = Array.from({ length: 120 }, (_, i) => makeFenceTableTail(i));

// ---------------------------------------------------------------------------
// 3 & 4. lastBlockBoundary & fenceLines fixtures
// ---------------------------------------------------------------------------
function makeMultiBlockReply(seed: number): string {
  const parts: string[] = [];
  for (let b = 0; b < 12; b += 1) {
    if (b % 4 === 0) {
      parts.push(
        `## Section ${seed}.${b}\n\nExplanation paragraph with details about item ${b} and **emphasis**.\nSecond line of paragraph.`,
      );
    } else if (b % 4 === 1) {
      const items = Array.from({ length: 12 }, (_, k) => `- Bullet ${k} for block ${b} with \`code_${k}\``).join("\n");
      parts.push(items);
    } else if (b % 4 === 2) {
      const code = Array.from({ length: 14 }, (_, k) => `  fn step_${k}(x: usize) -> usize { x + ${k} }`).join("\n");
      parts.push(`\`\`\`rust\n${code}\n\`\`\``);
    } else {
      parts.push(`$$\n\\alpha_${b} + \\beta_${b} = \\gamma_${b}\n$$`);
    }
  }
  const joined = parts.join("\n\n");
  return seed % 5 === 0 ? joined.replace(/\n/g, "\r\n") : joined;
}

const multiBlockReplies = Array.from({ length: 80 }, (_, i) => makeMultiBlockReply(i));
const fenceReplies = Array.from({ length: 120 }, (_, i) => makeMultiBlockReply(i));

// ---------------------------------------------------------------------------
// 5. IncrementalMarkdown streaming replay fixtures (realistic long open blocks)
// ---------------------------------------------------------------------------
const streamListDoc = [
  "## Detailed audit findings\n",
  ...Array.from(
    { length: 45 },
    (_, i) =>
      `- Finding #${i + 1}: updated \`webviews/src/module_${i}.ts\` to avoid **re-scanning** line buffers and preserve [reference ${i}](https://example.com/${i}).`,
  ),
  "\n\nSummary: all 45 items verified.",
].join("\n");

const streamTableDoc = [
  "Benchmark results:\n",
  "| Case | Before | After | Speedup |",
  "|:---|---:|---:|---:|",
  ...Array.from(
    { length: 40 },
    (_, i) => `| case_${i}.hotpath | ${(10 + i * 0.3).toFixed(2)}ms | ${(1 + i * 0.04).toFixed(2)}ms | 8.5x |`,
  ),
  "\nDone.",
].join("\n");

const streamCodeDoc = [
  "Implementation:\n\n```ts",
  ...Array.from(
    { length: 80 },
    (_, i) => `export function helper_${i}(input: string): number { return input.length + ${i}; }`,
  ),
  "```\n\nAll tests pass.",
].join("\n");

const streamDocs = [streamListDoc, streamTableDoc, streamCodeDoc];

// ---------------------------------------------------------------------------
// 6. fenceStep lines
// ---------------------------------------------------------------------------
const fenceTestLines: string[] = [];
for (let i = 0; i < 6000; i += 1) {
  const m = i % 20;
  if (m === 0) fenceTestLines.push("```typescript");
  else if (m === 9) fenceTestLines.push("```");
  else if (m === 10) fenceTestLines.push("  ````markdown");
  else if (m === 13) fenceTestLines.push("  ```ts");
  else if (m === 15) fenceTestLines.push("  ```");
  else if (m === 18) fenceTestLines.push("  ````  ");
  else if (m === 5) fenceTestLines.push("inline ```code``` not a fence");
  else fenceTestLines.push(`  const value_${i} = compute_step(${i}) + "hello world";`);
}

// ---------------------------------------------------------------------------
// 7 & 8. isPromptMarkdown fixtures (cold per round + warm)
// ---------------------------------------------------------------------------
function makePromptSet(roundTag: number): string[] {
  const out: string[] = [];
  for (let i = 0; i < 240; i += 1) {
    const kind = i % 10;
    const tag = `r${roundTag}_${i}`;
    if (kind === 0 || kind === 1 || kind === 2) {
      // Plain multi-line prose with snake_case, URLs, prices, issues (false)
      out.push(
        `Please check user_id_${tag} and account_status in https://example.com/a_b?x=${i}#frag.\n` +
          `It costs $5 or $12.50, see #123 and #456, 2 * 3 = 6, array[0] and a | b.\n` +
          `Also keep __init__.py and ~/notes/file_name.txt unchanged.\n`.repeat(8),
      );
    } else if (kind === 3) {
      // Large 12KB CRLF plain log paste (false - worst case for replace + regex + split)
      const line = `2026-12-27 INFO worker_${tag} processed batch_id=${i} latency=4.2ms status=ok path=/var/log/app_server.log\r\n`;
      out.push(line.repeat(110));
    } else if (kind === 4) {
      // Large 10KB pipe-heavy non-table paste (false - stresses hasTable)
      const line = `grep foo | awk {print } | sed s/a/b/ # step ${tag} --verbose\n`;
      out.push(line.repeat(120));
    } else if (kind === 5) {
      // Block list at end after plain prose (true)
      out.push(`Context for ${tag}:\nSome plain lines\nMore plain lines\n- fix bug ${i}\n- add tests`);
    } else if (kind === 6) {
      // Table in CRLF (true)
      out.push(`Summary ${tag}\r\n\r\n| Metric | Value |\r\n| --- | ---: |\r\n| p50 | ${i}ms |`);
    } else if (kind === 7) {
      // Inline bold / code / link late in prompt (true)
      out.push(`${"plain text words here ".repeat(30)} see **important ${tag}** in [docs](https://example.com/${tag})`);
    } else if (kind === 8) {
      // Fence block (true)
      out.push(`Run this (${tag}):\n\`\`\`sh\nbun test\n\`\`\``);
    } else {
      // Unpaired markers (false)
      out.push(`check ${tag} with **a*b** and [unclosed bracket and lone \` tick and a ** b and ---\n`.repeat(15));
    }
  }
  return out;
}

const coldPromptRounds = Array.from({ length: TOTAL_ROUNDS }, (_, r) => makePromptSet(r));
const warmPrompts = makePromptSet(999);

// ---------------------------------------------------------------------------
// 9. markdownCut fixtures
// ---------------------------------------------------------------------------
function makeCutCard(seed: number): string {
  const kind = seed % 5;
  if (kind === 0) {
    // Fenced code cut inside second block
    const lines = Array.from({ length: 24 }, (_, k) => `const x_${k} = ${k + seed};`).join("\n");
    return `Completed refactoring pass ${seed}.\n\n\`\`\`ts\n${lines}\nconst cut_line = "incomp…`;
  }
  if (kind === 1) {
    // Long list cut in last item
    const items = Array.from({ length: 30 }, (_, k) => `- Checked **item_${seed}_${k}** in \`file_${k}.ts\``).join(
      "\n",
    );
    return `Audit summary:\n\n${items}\n- Final item cut inside **bo…`;
  }
  if (kind === 2) {
    // Single block cut (triggers plainWords + shownOfCut escaping!)
    return `## Summary ${seed}: fixed **auth_token** handling in [the router](https://example.com/pr/${seed}) with \`strict_mode\` and _inline_ ~~old~~ notes plus cut [link](https://example.com/incomp…`;
  }
  if (kind === 3) {
    // Cut at start (wholeBlocksAfter) starting inside a fence
    const body = Array.from({ length: 20 }, (_, k) => `  log("step ${seed}_${k}");`).join("\n");
    return `…partial_fence_line\n${body}\n\`\`\`\n\nSecond paragraph after closing fence with **bold**.\n\n- Next step 1\n- Next step 2`;
  }
  // Cut at start without fence
  return `…mid-sentence tail ${seed}\nstill same block\n\nFirst whole paragraph after cut.\n\n\`\`\`sh\necho ok\n\`\`\``;
}

const cutCards = Array.from({ length: 180 }, (_, i) => makeCutCard(i));

// ---------------------------------------------------------------------------
// 10. normalizeMath fixtures
// ---------------------------------------------------------------------------
function makeMathLines(seed: number): string[] {
  const lines: string[] = [];
  for (let i = 0; i < 60; i += 1) {
    if (i === 10 && seed % 3 !== 2) {
      lines.push("  \\[");
      lines.push(`    f_${seed}(x) = \\sum_{k=0}^{n} a_k x^k`);
      lines.push("  \\]");
    } else if (i === 25) {
      lines.push("```tex");
      lines.push("\\[ not math inside fence \\]");
      lines.push("```");
    } else if (i === 40 && seed % 2 === 0) {
      lines.push("\\[This bracket is escaped prose.\\]");
    } else if (i === 50 && seed % 3 === 0) {
      lines.push(`\\[ x_${seed}^2 + y_${seed}^2 = r^2 \\]`);
    } else {
      lines.push(`Normal explanation line ${i} of document ${seed} without display brackets.`);
    }
  }
  return lines;
}

const mathDocs = Array.from({ length: 120 }, (_, i) => makeMathLines(i));

// ---------------------------------------------------------------------------
// Run benchmarks
// ---------------------------------------------------------------------------
const results: BenchResult[] = [];

results.push(
  bench(
    "safe_tail.streaming_prose",
    ROUNDS,
    () => {
      let acc = 2166136261;
      for (let i = 0; i < proseTails.length; i += 1) {
        const out = safeTail(proseTails[i]!);
        acc = hashNum(acc, out.length);
      }
      return acc;
    },
    () => {
      let acc = 2166136261;
      for (let i = 0; i < proseTails.length; i += 1) acc = hashStr(acc, safeTail(proseTails[i]!));
      return acc;
    },
  ),
);

results.push(
  bench(
    "safe_tail.fence_and_table",
    ROUNDS,
    () => {
      let acc = 2166136261;
      for (let i = 0; i < fenceTableTails.length; i += 1) {
        const out = safeTail(fenceTableTails[i]!);
        acc = hashNum(acc, out.length);
      }
      return acc;
    },
    () => {
      let acc = 2166136261;
      for (let i = 0; i < fenceTableTails.length; i += 1) acc = hashStr(acc, safeTail(fenceTableTails[i]!));
      return acc;
    },
  ),
);

results.push(
  bench(
    "incremental.last_boundary",
    ROUNDS,
    () => {
      let acc = 2166136261;
      for (let i = 0; i < multiBlockReplies.length; i += 1) {
        acc = hashNum(acc, lastBlockBoundary(multiBlockReplies[i]!, 0));
      }
      return acc;
    },
    () => {
      let acc = 2166136261;
      for (let i = 0; i < multiBlockReplies.length; i += 1) {
        acc = hashNum(acc, lastBlockBoundary(multiBlockReplies[i]!, 0));
      }
      return acc;
    },
  ),
);

results.push(
  bench(
    "incremental.fence_lines",
    ROUNDS,
    () => {
      let acc = 2166136261;
      for (let i = 0; i < fenceReplies.length; i += 1) {
        acc = hashNum(acc, fenceLines(fenceReplies[i]!));
      }
      return acc;
    },
    () => {
      let acc = 2166136261;
      for (let i = 0; i < fenceReplies.length; i += 1) {
        acc = hashNum(acc, fenceLines(fenceReplies[i]!));
      }
      return acc;
    },
  ),
);

results.push(
  bench(
    "incremental.stream_replay",
    ROUNDS,
    () => {
      let acc = 2166136261;
      for (let d = 0; d < streamDocs.length; d += 1) {
        const doc = streamDocs[d]!;
        const parser = new IncrementalMarkdown();
        for (let end = 24; end <= doc.length; end += 24) {
          parser.advance(doc.slice(0, end), { streaming: true });
          acc = hashNum(acc, parser.closedCount * 31 + parser.tailBlocks.length);
        }
        parser.advance(doc, { streaming: false });
        acc = hashNum(acc, parser.closedCount * 31 + parser.tailBlocks.length);
      }
      return acc;
    },
    () => {
      let acc = 2166136261;
      for (let d = 0; d < streamDocs.length; d += 1) {
        const doc = streamDocs[d]!;
        const parser = new IncrementalMarkdown();
        for (let end = 24; end <= doc.length; end += 24) {
          parser.advance(doc.slice(0, end), { streaming: true });
          acc = hashNum(acc, parser.closedCount * 31 + parser.tailBlocks.length);
        }
        parser.advance(doc, { streaming: false });
        acc = hashNum(acc, parser.closedCount * 31 + parser.tailBlocks.length);
        for (const b of parser.closedBlocks) acc = hashStr(acc, b.block.type);
        for (const b of parser.tailBlocks) acc = hashStr(acc, b.block.type);
      }
      return acc;
    },
  ),
);

results.push(
  bench(
    "fence_rule.step_lines",
    ROUNDS,
    () => {
      let fence = 0;
      let acc = 2166136261;
      for (let i = 0; i < fenceTestLines.length; i += 1) {
        fence = fenceStep(fence, fenceTestLines[i]!);
        acc = hashNum(acc, fence);
      }
      return acc;
    },
    () => {
      let fence = 0;
      let acc = 2166136261;
      for (let i = 0; i < fenceTestLines.length; i += 1) {
        fence = fenceStep(fence, fenceTestLines[i]!);
        acc = hashNum(acc, fence);
      }
      return acc;
    },
  ),
);

results.push(
  bench(
    "prompt_md.detect_cold",
    ROUNDS,
    (round) => {
      const set = coldPromptRounds[round % coldPromptRounds.length]!;
      let acc = 2166136261;
      for (let i = 0; i < set.length; i += 1) {
        acc = hashNum(acc, isPromptMarkdown(set[i]!) ? 1 : 0);
      }
      return acc;
    },
    () => {
      const set = coldPromptRounds[0]!;
      let acc = 2166136261;
      for (let i = 0; i < set.length; i += 1) {
        acc = hashNum(acc, isPromptMarkdown(set[i]!) ? 1 : 0);
      }
      return acc;
    },
  ),
);

results.push(
  bench(
    "prompt_md.detect_warm",
    ROUNDS,
    () => {
      let acc = 2166136261;
      for (let i = 0; i < warmPrompts.length; i += 1) {
        acc = hashNum(acc, isPromptMarkdown(warmPrompts[i]!) ? 1 : 0);
      }
      return acc;
    },
    () => {
      let acc = 2166136261;
      for (let i = 0; i < warmPrompts.length; i += 1) {
        acc = hashNum(acc, isPromptMarkdown(warmPrompts[i]!) ? 1 : 0);
      }
      return acc;
    },
  ),
);

results.push(
  bench(
    "markdown_cut.blocks_words",
    ROUNDS,
    () => {
      let acc = 2166136261;
      for (let i = 0; i < cutCards.length; i += 1) {
        const card = cutCards[i]!;
        acc = hashNum(acc, isCappedPreview(card, card.length + 2) ? 1 : 0);
        acc = hashNum(acc, wholeBlocksBefore(card).length);
        acc = hashNum(acc, wholeBlocksAfter(card).length);
        acc = hashNum(acc, plainWords(card).length);
        acc = hashNum(acc, shownOfCut(card).length);
      }
      return acc;
    },
    () => {
      let acc = 2166136261;
      for (let i = 0; i < cutCards.length; i += 1) {
        const card = cutCards[i]!;
        acc = hashNum(acc, isCappedPreview(card, card.length + 2) ? 1 : 0);
        acc = hashStr(acc, wholeBlocksBefore(card));
        acc = hashStr(acc, wholeBlocksAfter(card));
        acc = hashStr(acc, plainWords(card));
        acc = hashStr(acc, shownOfCut(card));
      }
      return acc;
    },
  ),
);

results.push(
  bench(
    "math_delim.normalize",
    ROUNDS,
    () => {
      let acc = 2166136261;
      for (let i = 0; i < mathDocs.length; i += 1) {
        const out = normalizeMath(mathDocs[i]!);
        acc = hashNum(acc, out.length);
      }
      return acc;
    },
    () => {
      let acc = 2166136261;
      for (let i = 0; i < mathDocs.length; i += 1) {
        const out = normalizeMath(mathDocs[i]!);
        for (let j = 0; j < out.length; j += 1) acc = hashStr(acc, out[j]!);
      }
      return acc;
    },
  ),
);

console.log(`JSON_SUMMARY=${JSON.stringify(results)}`);
