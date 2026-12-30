/// <reference types="bun" />
// l10n-allow-file: bench output labels, not shipped UI.
//
// Deterministic pure-Bun micro-suite measuring Wave 20A prose link, path, bare-file, GitHub ref,
// helper-ID, and cmux deeplink extraction hot paths (both cold unique inputs and warm scroll-remount
// / re-render reads):
//   1. text_links.cold        textLinks() across 120 unique fresh paragraphs per round
//   2. text_links.warm        textLinks() re-read across 240 settled paragraphs (scroll remount)
//   3. code_path.inline       codePath() + relativeCodePath() + linkPath() + foreignFileIds() + isDeniedPath() across 1,200 spans
//   4. bare_files.cold        bareFileNames() + replyFolders() across 120 unique fresh paragraphs & replies per round
//   5. bare_files.warm        bareFileNames() + replyFolders() re-read across 240 settled paragraphs & replies
//   6. github_refs.cold       githubReferences() + commitReferences() + runReferences() + mentionedRepository() across 120 unique inputs
//   7. mentioned_repo.warm    mentionedRepository() re-read across 240 settled replies
//   8. helper_refs.cold       helperReferences() across 240 paragraphs (24-helper index) + helperLinksKey()
//   9. prose_ids.combined     proseIds(text, opts, scanProseFlags(text)) end-to-end across 240 paragraphs
//  10. cmux_links.cold        cmuxLinkTarget() across 600 unique fresh URLs per round
//  11. cmux_links.warm        cmuxLinkTarget() re-read across 1,200 repeated URLs (multi-reader chip/resolve/summary)
//
// Run on the CI fleet:
//   cd webviews && cmux-ci test -- "bun bench/prose-links-refs.bench.ts"
// Or pass a source root for exact before/after A/B on the same host:
//   bun bench/prose-links-refs.bench.ts [SRC_ROOT]

import { resolve } from "node:path";

const srcRoot = resolve(process.argv[2] ?? `${import.meta.dir}/../src`);
const pathsMod = await import(`${srcRoot}/agent-session/acpmux/chips/paths.ts`);
const replyFoldersMod = await import(`${srcRoot}/agent-session/acpmux/chips/replyFolders.ts`);
const githubRefsMod = await import(`${srcRoot}/githubReferences.ts`);
const helperLinksMod = await import(`${srcRoot}/agent-session/acpmux/conversation/helperLinks.ts`);
const proseIdsMod = await import(`${srcRoot}/agent-session/acpmux/conversation/proseIds.ts`);
const proseScanMod = await import(`${srcRoot}/agent-session/acpmux/conversation/proseScan.ts`);
const cmuxLinksMod = await import(`${srcRoot}/agent-session/acpmux/conversation/cmuxLinks.ts`);

function buildParagraphs(seed: number, count: number): string[] {
  const out: string[] = [];
  for (let i = 0; i < count; i += 1) {
    const id = seed * 1000 + i;
    const k = i % 6;
    if (k === 0) {
      out.push(
        `Updated /Users/dev/project/webviews/src/agent-session/acpmux/chips/paths.ts:${100 + (id % 200)} and ~/work/repo/docs/guide-${id}.md to fix PR manaflow-ai/cmux#${80000 + id}. See https://github.com/manaflow-ai/cmux/pull/${80000 + id}?w=1 for details (and/or fallback at src/app.ts:${10 + (id % 90)}:4).`,
      );
    } else if (k === 1) {
      out.push(
        `Investigated commit a1b2c3d4 and manaflow-ai/cmux@deadb33f9012 in build 4270949510401 (rerun 42709495104) for run-${id}. Also compared chromium-fixed-${id}.png, notes_v${id}.md, and console.log output against example.com/status and v1.2.${id % 9} without touching .ssh/id_rsa.`,
      );
    } else if (k === 2) {
      out.push(
        `Worker 11112222-3333-4444-5555-666677778888 (short aabbcc01) and lane-worker-04 finished scanning webviews/src/githubReferences.ts and ./bench/report-${id}.json; no regressions on true/false flags, e.g. #${120 + id}, or plain English prose like defaced/acceded feedback 12345678.`,
      );
    } else if (k === 3) {
      out.push(
        `Checked file:///Users/dev/repo/README-${id}.md:12 and ../shared/config-${id}.yaml alongside https://cmux.com/deeplink/agent?harness=claude&session=sess-${id}&host=mac-1&name=wave20a. Look at libfile_AbCd1234EfGh and sediment://file_${id} when cleaning up old logs.`,
      );
    } else if (k === 4) {
      out.push(
        `Summary for turn ${id}: verified 14 unit tests across packages/core/index.ts, webviews/src/agent-session/acpmux/conversation/proseIds.ts, and scripts/ci/check.py. Mentioned org-one/repo-two #${400 + id} and nightly-next build #4270949510402 after commit 9f8e7d6c5b4a.`,
      );
    } else {
      out.push(
        `Plain commentary for step ${id}: the renderer keeps virtualized rows stable while streaming tokens, avoids forced layout reads on e.g. resize/scroll, and leaves ratio 3/4, C#, F#7, and deadbeef untouched in normal prose.`,
      );
    }
  }
  return out;
}

function buildReplies(seed: number, count: number): string[] {
  const out: string[] = [];
  for (let i = 0; i < count; i += 1) {
    const id = seed * 1000 + i;
    out.push(
      [
        `Checked [guide](/Users/dev/repo/docs/guide-${id}.md) and \`~/work/out/report-${id}.pdf\`.`,
        "```ts",
        `const url = "https://github.com/ignored/inside-fence/pull/${id}";`,
        `const ref = "other/code#${id}";`,
        "```",
        `Also wrote /tmp/run-${id}/trace.log and saw https://github.com/manaflow-ai/cmux/pull/${85000 + id} alongside benchmark_${id}.png and summary.json.`,
      ].join("\n"),
    );
  }
  return out;
}

function buildInlineSpans(count: number): string[] {
  const samples = [
    "/Users/dev/project/src/index.ts:42:8",
    "~/notes/todo.md",
    "./relative/file.tsx",
    "../parent/dir/",
    "src/agent-session/acpmux/chips/paths.ts:120",
    "webviews/src/githubReferences.ts",
    "file:///Users/dev/Application%20Support/app.log:9",
    "file:///Users/dev/repo/README.md:12",
    "https://github.com/manaflow-ai/cmux/pull/89509",
    "git status --short",
    "npm run build -- --watch",
    "/Users/dev/.ssh/id_ed25519",
    "/Users/dev/project/.env.local",
    "libfile_AbCdEf123456",
    "sediment://blob_9921-a",
    "/src/${variant}-320.png",
  ];
  const out: string[] = [];
  for (let i = 0; i < count; i += 1) {
    out.push(samples[i % samples.length]!);
  }
  return out;
}

function buildHelperIndex() {
  const targets = [];
  const agents = [];
  const childSessions = [];
  for (let i = 0; i < 24; i += 1) {
    const hex = i.toString(16).padStart(2, "0");
    const uuid = i === 0 ? "11112222-3333-4444-5555-666677778888" : `${hex}${hex}1122-3344-5566-7788-9900aabbcc${hex}`;
    const shortHex = i === 0 ? "aabbcc01" : `f0${hex}9a7b`;
    const nonHex = i % 3 === 0 ? `lane-worker-${String(i).padStart(2, "0")}` : undefined;
    const ids = nonHex ? [uuid, shortHex, nonHex] : [uuid, shortHex];
    targets.push({
      id: uuid,
      kind: i % 2 === 0 ? ("subsession" as const) : ("subagent" as const),
      label: `Worker ${i}`,
      ids,
      open: () => {},
    });
    agents.push({
      id: uuid,
      agentId: shortHex,
      child: i % 2 === 0 ? uuid : undefined,
      name: `Worker ${i}`,
      task: `Task ${i}`,
      harness: "claude",
    });
    childSessions.push({
      sessionId: uuid,
      agentSessionId: shortHex,
      displayName: `Worker ${i}`,
      title: `Task ${i}`,
      harness: "claude",
    });
  }
  return {
    index: helperLinksMod.createHelperLinkIndex(targets),
    agents,
    childSessions,
  };
}

function buildCmuxLinks(seed: number, count: number): string[] {
  const out: string[] = [];
  for (let i = 0; i < count; i += 1) {
    const id = seed * 10000 + i;
    const hex8 = (id >>> 0).toString(16).padStart(8, "0");
    const hex32 = `${hex8}${hex8}${hex8}${hex8}`;
    const k = i % 10;
    if (k === 0) out.push(`cmux://workspace/ws_${hex32}?machine=machine_${hex32}`);
    else if (k === 1) out.push(`cmux-nightly://pane/pane_${hex32}`);
    else if (k === 2) out.push(`cmux://tab/tab_${hex32}`);
    else if (k === 3) out.push(`cmux://session/sess_${id}#turn-${i}`);
    else if (k === 4) out.push(`cmux://chief/${hex8}/session/chief_${id}`);
    else if (k === 5) out.push(`cmux-dev-abc://agent/claude/sess-${id}?host=mac-1&name=wave-${i}`);
    else if (k === 6) out.push(`cmux://group/grp_${hex8}0123456789ab/workspace/ws_${hex32}`);
    else if (k === 7) out.push(`https://cmux.com/deeplink/agent?harness=codex&session=s-${id}&host=box&name=rev`);
    else if (k === 8) out.push(`https://www.cmux.com/en-US/deeplink/agent?id=aid-${hex8}0123456789ab`);
    else out.push(`https://github.com/manaflow-ai/cmux/pull/${80000 + id}`);
  }
  return out;
}

const WARMUP = 5;
const ROUNDS = 15;
const TOTAL = WARMUP + ROUNDS;

// Unique batches per round for cold measurements so bounded LRU caches never fire on cold benchmarks.
const coldParagraphBatches = Array.from({ length: TOTAL }, (_, r) => buildParagraphs(r + 1, 120));
const coldReplyBatches = Array.from({ length: TOTAL }, (_, r) => buildReplies(r + 1, 120));
const coldCmuxBatches = Array.from({ length: TOTAL }, (_, r) => buildCmuxLinks(r + 1, 600));

const warmParagraphs = buildParagraphs(900, 240);
const warmReplies = buildReplies(900, 240);
const warmCmuxBase = buildCmuxLinks(900, 240);
const warmCmuxUrls = Array.from({ length: 1200 }, (_, i) => warmCmuxBase[i % warmCmuxBase.length]!);
const inlineSpans = buildInlineSpans(1200);
const { index: helperIndex, agents, childSessions } = buildHelperIndex();
const warmFlags = warmParagraphs.map((p) => proseScanMod.scanProseFlags(p));

function bench(name: string, rounds: number, fn: (round: number) => number) {
  let sink = 0;
  for (let w = 0; w < WARMUP; w += 1) sink ^= fn(w);
  const samples: number[] = [];
  for (let r = 0; r < rounds; r += 1) {
    const t0 = performance.now();
    sink ^= fn(WARMUP + r);
    samples.push(performance.now() - t0);
  }
  samples.sort((a, b) => a - b);
  const median = samples[Math.floor(samples.length / 2)]!;
  const mean = samples.reduce((a, b) => a + b, 0) / samples.length;
  console.log(`${name.padEnd(28)} median=${median.toFixed(3)}ms  mean=${mean.toFixed(3)}ms  (sink=${sink})`);
  return { name, medianMs: median, meanMs: mean, sink };
}

const results = [
  bench("text_links.cold", ROUNDS, (r) => {
    const batch = coldParagraphBatches[r]!;
    let total = 0;
    for (let i = 0; i < batch.length; i += 1) total += pathsMod.textLinks(batch[i]!).length;
    return total;
  }),
  bench("text_links.warm", ROUNDS, () => {
    let total = 0;
    for (let i = 0; i < warmParagraphs.length; i += 1) total += pathsMod.textLinks(warmParagraphs[i]!).length;
    return total;
  }),
  bench("code_path.inline", ROUNDS, () => {
    let total = 0;
    for (let i = 0; i < inlineSpans.length; i += 1) {
      const s = inlineSpans[i]!;
      if (pathsMod.codePath(s)) total += 1;
      if (pathsMod.relativeCodePath(s)) total += 2;
      if (pathsMod.linkPath(s)) total += 4;
      if (pathsMod.isDeniedPath(s)) total += 8;
      total += pathsMod.foreignFileIds(s, 2).length;
    }
    return total;
  }),
  bench("bare_files.cold", ROUNDS, (r) => {
    const pBatch = coldParagraphBatches[r]!;
    const rBatch = coldReplyBatches[r]!;
    let total = 0;
    for (let i = 0; i < pBatch.length; i += 1) total += replyFoldersMod.bareFileNames(pBatch[i]!).length;
    for (let i = 0; i < rBatch.length; i += 1) total += replyFoldersMod.replyFolders(rBatch[i]!).length;
    return total;
  }),
  bench("bare_files.warm", ROUNDS, () => {
    let total = 0;
    for (let i = 0; i < warmParagraphs.length; i += 1)
      total += replyFoldersMod.bareFileNames(warmParagraphs[i]!).length;
    for (let i = 0; i < warmReplies.length; i += 1) total += replyFoldersMod.replyFolders(warmReplies[i]!).length;
    return total;
  }),
  bench("github_refs.cold", ROUNDS, (r) => {
    const pBatch = coldParagraphBatches[r]!;
    const rBatch = coldReplyBatches[r]!;
    let total = 0;
    for (let i = 0; i < pBatch.length; i += 1) {
      const p = pBatch[i]!;
      total += githubRefsMod.githubReferences(p, "manaflow-ai/cmux", "issues", false).length;
      total += githubRefsMod.commitReferences(p, "manaflow-ai/cmux", true).length;
      total += githubRefsMod.runReferences(p, "manaflow-ai/cmux").length;
    }
    for (let i = 0; i < rBatch.length; i += 1) {
      if (githubRefsMod.mentionedRepository(rBatch[i]!)) total += 1;
    }
    return total;
  }),
  bench("mentioned_repo.warm", ROUNDS, () => {
    let total = 0;
    for (let i = 0; i < warmReplies.length; i += 1) {
      if (githubRefsMod.mentionedRepository(warmReplies[i]!)) total += 1;
    }
    return total;
  }),
  bench("helper_refs.cold", ROUNDS, () => {
    let total = 0;
    for (let i = 0; i < warmParagraphs.length; i += 1) {
      total += helperLinksMod.helperReferences(warmParagraphs[i]!, helperIndex).length;
    }
    for (let i = 0; i < 40; i += 1) {
      total += helperLinksMod.helperLinksKey(agents as never, childSessions as never, "claude").length;
    }
    return total;
  }),
  bench("prose_ids.combined", ROUNDS, () => {
    let total = 0;
    for (let i = 0; i < warmParagraphs.length; i += 1) {
      total += proseIdsMod.proseIds(
        warmParagraphs[i]!,
        { repository: "manaflow-ai/cmux", quietCommits: true, helpers: helperIndex },
        warmFlags[i],
      ).length;
    }
    return total;
  }),
  bench("cmux_links.cold", ROUNDS, (r) => {
    const batch = coldCmuxBatches[r]!;
    let total = 0;
    for (let i = 0; i < batch.length; i += 1) {
      if (cmuxLinksMod.cmuxLinkTarget(batch[i]!)) total += 1;
    }
    return total;
  }),
  bench("cmux_links.warm", ROUNDS, () => {
    let total = 0;
    for (let i = 0; i < warmCmuxUrls.length; i += 1) {
      if (cmuxLinksMod.cmuxLinkTarget(warmCmuxUrls[i]!)) total += 1;
    }
    return total;
  }),
];

console.log(`JSON_SUMMARY ${JSON.stringify(results)}`);
