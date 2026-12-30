/// <reference types="bun" />
// l10n-allow-file: bench output labels, not shipped UI.
//
// Deterministic pure-Bun micro-suite measuring Wave 22A tool normalization, envelope image
// scanning, tool result classification, failure extraction, and cmux_exec script analysis
// hot paths (cold unique inputs and warm settled re-reads):
//   1. tool_names.kind_cold       toolKind() across 1,200 cold tool snapshots (incl. large Edit/Write/Bash JSON)
//   2. tool_names.for_name        toolForName() across 4,000 harness/unknown tool names
//   3. tool_names.canonical_cold  canonicalCall() across 1,000 cold harness snapshots
//   4. tool_result.env_images     envelopeImages() across 600 unique tool outputs (JSON/MCP/prose-image/image)
//   5. tool_result.classify_cold  toolResult() + formatToolText() across 300 unique outputs (MD/log/code/MCP)
//   6. tool_result.classify_warm  formatToolText() across 240 settled tool outputs (scroll remount / Find)
//   7. tool_failure.cold          toolFailure() across 250 unique failed shell/hook/JSON/timeout tool snapshots
//   8. tool_failure.warm          toolFailure() + shellOutput() + callOutput() across 250 settled failed tools
//   9. cmux_exec.view_cold        execView() across 120 unique cmux_exec scripts + JSON answers
//  10. cmux_exec.classify_title   isCmuxCall() + isCmuxExec() + execTitle() across 1,200 calls
//
// Run on the CI fleet:
//   cd webviews && cmux-ci test -- "bun bench/tool-pipeline-hotpaths.bench.ts"
// Or pass a source root for exact before/after A/B on the same host:
//   bun bench/tool-pipeline-hotpaths.bench.ts [SRC_ROOT]

import { resolve } from "node:path";

const srcRoot = resolve(process.argv[2] ?? `${import.meta.dir}/../src`);
const toolNamesMod = await import(`${srcRoot}/agent-session/acpmux/toolNames.ts`);
const toolResultMod = await import(`${srcRoot}/agent-session/acpmux/conversation/toolResult.ts`);
const toolFailureMod = await import(`${srcRoot}/agent-session/acpmux/conversation/toolFailure.ts`);
const cmuxExecMod = await import(`${srcRoot}/agent-session/acpmux/conversation/cmuxExec.ts`);
const i18nMod = await import(`${srcRoot}/agent-session/acpmux/i18n.ts`);

const { canonicalCall, toolForName, toolKind } = toolNamesMod;
const { envelopeImages, formatToolText, toolResult } = toolResultMod;
const { callOutput, shellOutput, toolFailure } = toolFailureMod;
const { execTitle, execView, isCmuxCall, isCmuxExec } = cmuxExecMod;
const t = i18nMod.translatorFor("en");

function hashStr(h: number, s: string | undefined): number {
  if (!s) return h;
  let acc = h;
  for (let i = 0; i < s.length; i += 1) {
    acc = Math.imul(acc ^ s.charCodeAt(i), 16777619) >>> 0;
  }
  return acc;
}

function hashNum(h: number, n: number | undefined): number {
  if (n === undefined) return h;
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
  console.log(`${name.padEnd(28)} median=${med.toFixed(3)}ms  min=${min.toFixed(3)}ms  checksum=${checksum}`);
  return {
    name,
    medianMs: Number(med.toFixed(4)),
    minMs: Number(min.toFixed(4)),
    maxMs: Number(max.toFixed(4)),
    checksum,
  };
}

const LARGE_CODE_CHUNK = Array.from(
  { length: 120 },
  (_, k) => `export function computeMetric_${k}(value: number): number { return value * ${k + 1} + 7; }`,
).join("\n");

function buildToolNameBatch(seed: number, count: number): any[] {
  const out: any[] = [];
  for (let i = 0; i < count; i += 1) {
    const id = `tn-${seed}-${i}`;
    switch (i % 12) {
      case 0:
        out.push({
          id,
          title: `Edit src/components/Panel_${i}.tsx`,
          kind: "edit",
          status: "completed",
          inputSummary: JSON.stringify({
            file_path: `src/components/Panel_${i}.tsx`,
            old_string: `${LARGE_CODE_CHUNK}\n// old ${seed}-${i}`,
            new_string: `${LARGE_CODE_CHUNK}\n// new ${seed}-${i}`,
          }),
        });
        break;
      case 1:
        out.push({
          id,
          title: `Write src/generated/Schema_${i}.ts`,
          kind: "edit",
          status: "completed",
          inputSummary: JSON.stringify({
            file_path: `src/generated/Schema_${i}.ts`,
            content: `${LARGE_CODE_CHUNK}\n// schema ${seed}-${i}`,
          }),
        });
        break;
      case 2:
        out.push({
          id,
          title: `cargo test --package cmux-core -- test_case_${i}`,
          kind: "execute",
          command: `cargo test --package cmux-core -- test_case_${i}`,
          status: "completed",
          inputSummary: JSON.stringify({
            command: `cargo test --package cmux-core -- test_case_${i}`,
            description: `Run core tests batch ${seed}-${i}`,
          }),
        });
        break;
      case 3:
        out.push({
          id,
          title: `Read src/pages/view_${i}.ts`,
          kind: "read",
          status: "completed",
          inputSummary: JSON.stringify({ file_path: `src/pages/view_${i}.ts`, offset: 1, limit: 200 }),
        });
        break;
      case 4:
        out.push({
          id,
          title: `Grep useSession_${i}`,
          kind: "read",
          status: "completed",
          inputSummary: JSON.stringify({ pattern: `useSession_${i}`, path: "webviews/src" }),
        });
        break;
      case 5:
        out.push({
          id,
          title: `Glob src/**/*_${i}.ts`,
          kind: "read",
          status: "completed",
          inputSummary: JSON.stringify({ pattern: `src/**/*_${i}.ts` }),
        });
        break;
      case 6:
        out.push({
          id,
          title: `Fetching content from: https://docs.example.com/api/v${i}`,
          kind: "fetch",
          status: "completed",
        });
        break;
      case 7:
        out.push({
          id,
          title: `Searching the web for: "swiftui layout performance ${i}"`,
          kind: "search",
          status: "completed",
        });
        break;
      case 8:
        out.push({
          id,
          title: `src/foo_${i}.ts: oldValue => newValue`,
          kind: "edit",
          status: "completed",
        });
        break;
      case 9:
        out.push({
          id,
          title: `'**/*.{ts,tsx}' within webviews/src`,
          kind: "search",
          status: "completed",
        });
        break;
      case 10:
        out.push({
          id,
          title: `src/agent-session/file_${i}.ts`,
          kind: "read",
          status: "completed",
        });
        break;
      default:
        out.push({
          id,
          title: `Agent Explore module ${i}`,
          kind: "other",
          status: "completed",
          inputSummary: JSON.stringify({
            description: `Explore module ${i}`,
            prompt: `${LARGE_CODE_CHUNK}\nInspect module ${seed}-${i}`,
          }),
        });
        break;
    }
  }
  return out;
}

const TOOL_NAME_TOKENS = [
  "Read",
  "Edit",
  "Write",
  "Bash",
  "Grep",
  "Glob",
  "WebFetch",
  "WebSearch",
  "read_file",
  "grep_search",
  "run_shell_command",
  "mcp__cmux__cmux_exec",
  "mcp__github__get_pr",
  "custom_tool_name",
  "  SEARCH_FILE_CONTENT  ",
  "cargo",
];

function buildEnvelopeImageBatch(seed: number, count: number): string[] {
  const out: string[] = [];
  for (let i = 0; i < count; i += 1) {
    switch (i % 6) {
      case 0:
        out.push(
          JSON.stringify({
            items: Array.from({ length: 40 }, (_, k) => ({
              id: `item_${seed}_${i}_${k}`,
              title: `Workspace entry ${k}`,
              status: "active",
              count: k * 3,
            })),
          }),
        );
        break;
      case 1:
        out.push(
          JSON.stringify({
            content: [
              {
                type: "text",
                text: `Build #${seed}-${i} rendered the image preview cleanly with 0 errors across 42 routes.\nSee docs/image-pipeline.md for details.`,
              },
            ],
          }),
        );
        break;
      case 2:
        out.push(
          JSON.stringify(
            { name: `pkg-${seed}-${i}`, scripts: { build: "vp build", image: "sharp resize" }, version: "1.0.0" },
            null,
            2,
          ),
        );
        break;
      case 3:
        out.push(`Read 184 lines from src/views/Card_${seed}_${i}.tsx\nexport function Card() { return null; }`);
        break;
      case 4:
        out.push(
          JSON.stringify({
            output: `Ran check ${seed}-${i}: 128 passed, 0 failed in 0.42s`,
            metadata: { exit_code: 0, duration_seconds: 0.42 },
          }),
        );
        break;
      default:
        out.push(
          JSON.stringify({
            content: [
              { type: "text", text: `Captured screenshot ${seed}-${i}` },
              { type: "image", mimeType: "image/png", data: `iVBORw0KGgoAAAANSUhEUgAA${seed}${i}` },
            ],
          }),
        );
        break;
    }
  }
  return out;
}

function buildToolResultBatch(seed: number, count: number): string[] {
  const out: string[] = [];
  for (let i = 0; i < count; i += 1) {
    switch (i % 6) {
      case 0: {
        const md = [
          `# Report ${seed}-${i}`,
          ``,
          `Summary of **performance** improvements across *critical* paths:`,
          `- Eliminated regex backtracking in hot loops`,
          `- Reduced temporary allocations per render`,
          ``,
          "```ts",
          `import { fastScan } from "./scanner";`,
          `const result_${i} = fastScan(input);`,
          `export function run_${i}() { return result_${i}; }`,
          "```",
          ``,
          `| Metric | Before | After |`,
          `| --- | --- | --- |`,
          `| Latency | 12.4ms | 1.1ms |`,
        ].join("\n");
        out.push(JSON.stringify({ content: [{ type: "text", text: md }] }));
        break;
      }
      case 1: {
        const lines = Array.from(
          { length: 60 },
          (_, l) =>
            `2026-12-26T14:${String(l % 60).padStart(2, "0")}:01.123Z [info] worker=${i} step=${l} processed batch ${seed}`,
        );
        out.push(lines.join("\n"));
        break;
      }
      case 2: {
        const code = [
          `import { useMemo } from "react";`,
          `export function Component_${i}(props: { id: string }) {`,
          `  const label = props.id + "-${seed}";`,
          `  return label;`,
          `}`,
        ].join("\n");
        out.push(code);
        break;
      }
      case 3:
        out.push(
          JSON.stringify({
            jsonrpc: "2.0",
            id: i,
            result: {
              content: [{ type: "text", text: `Updated record ${seed}-${i} successfully.` }],
              structuredContent: { id: i, updated: true, tags: ["fast", "verified"] },
            },
          }),
        );
        break;
      case 4:
        out.push(
          JSON.stringify({
            output: JSON.stringify({ status: "ok", batch: seed, index: i, rows: [1, 2, 3, 4] }),
            metadata: { exit_code: 0 },
          }),
        );
        break;
      default:
        out.push(
          Array.from(
            { length: 20 },
            (_, l) => `Paragraph ${l} for run ${seed}-${i}: everything completed normally without issues.`,
          ).join("\n"),
        );
        break;
    }
  }
  return out;
}

function buildToolFailureBatch(seed: number, count: number): any[] {
  const out: any[] = [];
  for (let i = 0; i < count; i += 1) {
    const id = `tf-${seed}-${i}`;
    switch (i % 6) {
      case 0: {
        const bodyLines = Array.from(
          { length: 140 },
          (_, l) => `\x1b[2m[step ${l}]\x1b[0m running check ${seed}-${i}-${l} -> 0 errors, 0 failed`,
        );
        bodyLines.push(`\x1b[1;31merror[E0425]\x1b[0m: cannot find value \`missing_${seed}_${i}\` in this scope`);
        bodyLines.push(`  --> src/lib.rs:${i + 12}:9`);
        out.push({
          id,
          title: `cargo check --workspace`,
          kind: "execute",
          command: `cargo check --workspace`,
          status: "failed",
          output: `Exit code 1\n${bodyLines.join("\n")}`,
        });
        break;
      }
      case 1:
        out.push({
          id,
          title: `Bash`,
          kind: "execute",
          command: `rm -rf /tmp/foo_${i}`,
          status: "failed",
          output: `PreToolUse:Bash hook error: [~/hooks/guard.sh]: Blocked: destructive command ${seed}-${i} is not allowed`,
        });
        break;
      case 2:
        out.push({
          id,
          title: `Write deploy.yml`,
          kind: "edit",
          status: "failed",
          output: `The user doesn't want to proceed with this tool use. The tool use was rejected, the user said:\nPlease use staging config ${seed}-${i} instead.`,
        });
        break;
      case 3:
        out.push({
          id,
          title: `bun test`,
          kind: "execute",
          command: `bun test`,
          status: "failed",
          output: `Running suite ${seed}-${i}...\nCommand timed out after 120s`,
        });
        break;
      case 4:
        out.push({
          id,
          title: `mcp__github__get_pr`,
          kind: "other",
          status: "failed",
          output: JSON.stringify({
            isError: true,
            content: [
              {
                type: "text",
                text: JSON.stringify({
                  error: { message: `Rate limit exceeded for PR #${seed + i}`, code: "RATE_LIMITED" },
                }),
              },
            ],
          }),
        });
        break;
      default:
        out.push({
          id,
          title: `Read missing_${i}.ts`,
          kind: "read",
          status: "failed",
          output:
            "```text\n<tool_use_error>ENOENT: no such file or directory, open 'missing_" +
            seed +
            "_" +
            i +
            ".ts'</tool_use_error>\n```",
        });
        break;
    }
  }
  return out;
}

function buildCmuxExecBatch(seed: number, count: number): Array<{ tool: any; args: { script: string } }> {
  const out: Array<{ tool: any; args: { script: string } }> = [];
  for (let i = 0; i < count; i += 1) {
    const wsName = i % 3 === 0 ? `Workspace ${i % 17}` : `Release-${seed % 9}`;
    const blocks: string[] = [
      `// cmux_exec automation script #${seed}-${i}`,
      `/* Note: do not call cmux.fake_comment_call() or cu.fake_click() inside comments */`,
      `const note = "literal cmux.not_a_call() and 'cu.also_not_a_call()' with \\"escaped\\" quotes";`,
      `const docsHint = await cmux.docs("${i % 2 === 0 ? "workspace" : "terminal"}");`,
      `const list = await cmux.workspace_list();`,
      `const target = list.items.find((w) => w.title === "${wsName}");`,
    ];
    const repeats = 14 + (i % 22);
    for (let b = 0; b < repeats; b += 1) {
      blocks.push(
        `const tabs_${b} = await cmux.call("tab_list", { workspace: "${wsName}", page: ${b} });`,
        `if (tabs_${b}.items.length > ${b % 4}) {`,
        `  await cmux.tab_create_terminal({ workspace: "${wsName}", title: \`term-${seed}-${i}-${b}\` });`,
        `  await cu.screenshot({ target: "window-${b}" });`,
        `}`,
      );
    }
    blocks.push(`return { workspace: "${wsName}", done: true, count: ${repeats} };`);
    const script = blocks.join("\n");
    const answer = JSON.stringify({
      content: [
        {
          type: "text",
          text: JSON.stringify({
            calls: 4,
            call_log: [
              { name: "workspace_list", ok: true },
              { name: "tab_list", ok: true },
              { name: "tab_create_terminal", ok: true },
              { name: "cu_screenshot", ok: true },
            ],
            logs: [`checked ${wsName}`],
            result: { workspace: { title: wsName }, ok: true },
          }),
        },
      ],
    });
    out.push({
      tool: {
        id: `ce-${seed}-${i}`,
        title: "mcp__cmux__cmux_exec",
        kind: "other",
        status: i % 5 === 0 ? "in_progress" : "completed",
        output: i % 5 === 0 ? undefined : answer,
      },
      args: { script },
    });
  }
  return out;
}

const CMUX_CALLS = [
  { server: "cmux", tool: "cmux_exec", args: {} },
  { server: "cmux", tool: "cmux_docs", args: { query: "terminal" } },
  { server: "cmux", tool: "workspace_list", args: {} },
  { server: "cmux", tool: "workspace_get", args: {} },
  { server: "cmux", tool: "tab_create_terminal", args: {} },
  { server: "cmux", tool: "pane_update_layout", args: {} },
  { server: "cmux-next", tool: "terminal_history_read", args: {} },
  { server: "cmux_app", tool: "app_agent_open_tab", args: {} },
  { server: "cmux", tool: "forum_post_create", args: {} },
  { server: "github", tool: "pull_request_list", args: {} },
];

const toolKindRounds = Array.from({ length: TOTAL_ROUNDS }, (_, r) => buildToolNameBatch(r * 1300 + 11, 1200));
const toolCanonRounds = Array.from({ length: TOTAL_ROUNDS }, (_, r) => buildToolNameBatch(r * 1100 + 23, 1000));
const envImageRounds = Array.from({ length: TOTAL_ROUNDS }, (_, r) => buildEnvelopeImageBatch(r * 700 + 31, 600));
const toolResultRounds = Array.from({ length: TOTAL_ROUNDS }, (_, r) => buildToolResultBatch(r * 400 + 41, 300));
const toolResultWarmBatch = buildToolResultBatch(8801, 240).map((raw) => toolResult(raw).text);
const toolFailureColdRounds = Array.from({ length: TOTAL_ROUNDS }, (_, r) => buildToolFailureBatch(r * 300 + 53, 250));
const toolFailureWarmBatch = buildToolFailureBatch(9991, 250);
const cmuxExecRounds = Array.from({ length: TOTAL_ROUNDS }, (_, r) => buildCmuxExecBatch(r * 200 + 67, 120));
const cmuxTitleViews = cmuxExecRounds[0]!.map(({ tool, args }) => ({
  view: execView(tool, args),
  running: tool.status === "in_progress",
}));

const results: BenchResult[] = [];

results.push(
  bench(
    "tool_names.kind_cold",
    ROUNDS,
    (round) => {
      let h = 2166136261;
      for (const tool of toolKindRounds[round]!) {
        h = hashStr(h, toolKind(tool));
      }
      return h;
    },
    () => {
      let h = 2166136261;
      for (const tool of buildToolNameBatch(11, 60)) {
        h = hashStr(h, toolKind(tool));
      }
      return h;
    },
  ),
);

results.push(
  bench(
    "tool_names.for_name",
    ROUNDS,
    () => {
      let h = 2166136261;
      for (let i = 0; i < 250; i += 1) {
        for (const name of TOOL_NAME_TOKENS) {
          h = hashStr(h, toolForName(name));
        }
      }
      return h;
    },
    () => {
      let h = 2166136261;
      for (const name of TOOL_NAME_TOKENS) h = hashStr(h, toolForName(name));
      return h;
    },
  ),
);

results.push(
  bench(
    "tool_names.canonical_cold",
    ROUNDS,
    (round) => {
      let h = 2166136261;
      for (const tool of toolCanonRounds[round]!) {
        const c = canonicalCall(tool);
        if (c) {
          h = hashStr(h, c.tool);
          h = hashStr(h, c.input.path ?? c.input.pattern ?? c.input.url ?? c.input.query ?? c.input.command);
        }
      }
      return h;
    },
    () => {
      let h = 2166136261;
      for (const tool of buildToolNameBatch(23, 60)) {
        const c = canonicalCall(tool);
        if (c) {
          h = hashStr(h, c.tool);
          h = hashStr(h, c.input.path);
          h = hashStr(h, c.input.pattern);
          h = hashStr(h, c.input.url);
          h = hashStr(h, c.input.query);
          h = hashStr(h, c.input.command);
        }
      }
      return h;
    },
  ),
);

results.push(
  bench(
    "tool_result.env_images",
    ROUNDS,
    (round) => {
      let h = 2166136261;
      for (const output of envImageRounds[round]!) {
        const imgs = envelopeImages(output);
        h = hashNum(h, imgs.length);
        for (const img of imgs) h = hashStr(h, img);
      }
      return h;
    },
    () => {
      let h = 2166136261;
      for (const output of buildEnvelopeImageBatch(31, 60)) {
        const imgs = envelopeImages(output);
        h = hashNum(h, imgs.length);
        for (const img of imgs) h = hashStr(h, img);
      }
      return h;
    },
  ),
);

results.push(
  bench(
    "tool_result.classify_cold",
    ROUNDS,
    (round) => {
      let h = 2166136261;
      for (const output of toolResultRounds[round]!) {
        const res = toolResult(output);
        h = hashStr(h, res.lang);
        h = hashNum(h, res.text.length);
      }
      return h;
    },
    () => {
      let h = 2166136261;
      for (const output of buildToolResultBatch(41, 36)) {
        const res = toolResult(output);
        h = hashStr(h, res.lang);
        h = hashStr(h, res.text);
      }
      return h;
    },
  ),
);

results.push(
  bench(
    "tool_result.classify_warm",
    ROUNDS,
    () => {
      let h = 2166136261;
      for (const text of toolResultWarmBatch) {
        const fmt = formatToolText(text);
        h = hashStr(h, fmt.lang);
      }
      return h;
    },
    () => {
      let h = 2166136261;
      for (const text of toolResultWarmBatch.slice(0, 36)) {
        h = hashStr(h, formatToolText(text).lang);
      }
      return h;
    },
  ),
);

results.push(
  bench(
    "tool_failure.cold",
    ROUNDS,
    (round) => {
      let h = 2166136261;
      for (const tool of toolFailureColdRounds[round]!) {
        const f = toolFailure(tool);
        if (f) {
          h = hashStr(h, f.kind);
          h = hashStr(h, f.cause);
          h = hashNum(h, f.exitCode);
          h = hashNum(h, f.detail.length);
        }
      }
      return h;
    },
    () => {
      let h = 2166136261;
      for (const tool of buildToolFailureBatch(53, 36)) {
        const f = toolFailure(tool);
        if (f) {
          h = hashStr(h, f.kind);
          h = hashStr(h, f.hook);
          h = hashStr(h, f.cause);
          h = hashNum(h, f.exitCode);
          h = hashStr(h, f.output);
          h = hashStr(h, f.detail);
        }
      }
      return h;
    },
  ),
);

results.push(
  bench(
    "tool_failure.warm",
    ROUNDS,
    () => {
      let h = 2166136261;
      for (const tool of toolFailureWarmBatch) {
        const f = toolFailure(tool);
        const sh = shellOutput(tool);
        const co = callOutput(tool);
        h = hashStr(h, f?.kind);
        h = hashNum(h, sh?.length);
        h = hashNum(h, co?.length);
      }
      return h;
    },
    () => {
      let h = 2166136261;
      for (const tool of toolFailureWarmBatch.slice(0, 36)) {
        const f = toolFailure(tool);
        h = hashStr(h, f?.kind);
        h = hashStr(h, f?.cause);
        h = hashStr(h, shellOutput(tool));
        h = hashStr(h, callOutput(tool));
      }
      return h;
    },
  ),
);

results.push(
  bench(
    "cmux_exec.view_cold",
    ROUNDS,
    (round) => {
      let h = 2166136261;
      for (const { tool, args } of cmuxExecRounds[round]!) {
        const v = execView(tool, args);
        h = hashNum(h, v.scriptCalls.length);
        for (const c of v.scriptCalls) h = hashStr(h, c);
        h = hashStr(h, v.docsQuery);
        h = hashStr(h, v.workspace);
        h = hashNum(h, v.answer?.calls);
      }
      return h;
    },
    () => {
      let h = 2166136261;
      for (const { tool, args } of buildCmuxExecBatch(67, 24)) {
        const v = execView(tool, args);
        h = hashNum(h, v.docs ? 1 : 0);
        h = hashStr(h, v.docsQuery);
        h = hashStr(h, v.workspace);
        for (const c of v.scriptCalls) h = hashStr(h, c);
        h = hashNum(h, v.answer?.calls);
        h = hashNum(h, v.answer?.exact ? 1 : 0);
      }
      return h;
    },
  ),
);

results.push(
  bench(
    "cmux_exec.classify_title",
    ROUNDS,
    () => {
      let h = 2166136261;
      for (let i = 0; i < 120; i += 1) {
        for (const call of CMUX_CALLS) {
          h = hashNum(h, isCmuxCall(call as any) ? 1 : 0);
          h = hashNum(h, isCmuxExec(call as any) ? 1 : 0);
        }
        const entry = cmuxTitleViews[i]!;
        h = hashStr(h, execTitle(t, entry.view, entry.running));
      }
      return h;
    },
    () => {
      let h = 2166136261;
      for (const call of CMUX_CALLS) {
        h = hashNum(h, isCmuxCall(call as any) ? 1 : 0);
        h = hashNum(h, isCmuxExec(call as any) ? 1 : 0);
      }
      for (const entry of cmuxTitleViews.slice(0, 24)) {
        h = hashStr(h, execTitle(t, entry.view, entry.running));
      }
      return h;
    },
  ),
);

if (process.env.BENCH_JSON === "1") {
  console.log(`BENCH_JSON=${JSON.stringify(results)}`);
}
