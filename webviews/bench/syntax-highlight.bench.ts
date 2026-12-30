/// <reference types="bun" />
// l10n-allow-file: bench output labels, not shipped UI.
//
// Deterministic pure-Bun micro-suite measuring Wave 19A synchronous conversation syntax
// highlighting hot paths (jsHighlight.ts & shellHighlight.ts):
//   1. js_tokens.typical.cold         jsTokens() across 60 unique realistic cmux_exec scripts (~2.5KB each)
//   2. js_tokens.large_20k.cold       jsTokens() on unique 20KB scripts (MAX_HIGHLIGHTED_SCRIPT cap)
//   3. js_tokens.typical.warm         jsTokens() re-read on same 60 scripts (scroll-remount / re-render cache)
//   4. shell_tokens.mixed.cold        shellTokens() across 120 unique realistic Bash commands (pipes/flags/quotes/$()/redirects)
//   5. shell_tokens.heredoc_20k.cold  shellTokens() on unique 20KB shell scripts with heredocs, comments, and expansions
//   6. shell_tokens.mixed.warm        shellTokens() re-read on same 120 commands (virtualized scroll remounts)
//
// Run on the CI fleet:
//   cd webviews && cmux-ci test -- "bun bench/syntax-highlight.bench.ts"
// Or pass a source root for exact before/after A/B on the same host:
//   bun bench/syntax-highlight.bench.ts [SRC_ROOT]

import { resolve } from "node:path";

const srcRoot = resolve(process.argv[2] ?? `${import.meta.dir}/../src`);
const jsHighlightMod = await import(`${srcRoot}/agent-session/acpmux/conversation/jsHighlight.ts`);
const shellHighlightMod = await import(`${srcRoot}/agent-session/acpmux/conversation/shellHighlight.ts`);

function buildJsScript(seed: number, blocks: number): string {
  const parts: string[] = [
    `// cmux_exec batch script #${seed}`,
    `/* Collect workspace state, filter active panes, and apply layout updates */`,
    `const batchId = ${seed};`,
    `const config = { retries: 3, timeoutMs: 15_000, ratio: 0.75, mask: 0xff_00n, enabled: true, fallback: null };`,
  ];
  for (let i = 0; i < blocks; i += 1) {
    parts.push(
      `async function syncWorkspace_${i}(client, filterName) {`,
      `  const list = await client.call("workspace_list", { limit: ${20 + i}, includeArchived: false });`,
      `  const matched = list.items.filter((entry) => entry.title.startsWith(filterName) && entry.count >= ${i});`,
      `  for (const item of matched) {`,
      `    const detail = await client.workspace_get({ id: item.id, tag: \`ws-\${item.id}-${seed}-${i}\` });`,
      `    if (detail !== undefined && detail.score > 1.5e2) {`,
      `      await client.call("app_agent_open_tab", { session: detail.sessionId, workspace: item.id, dryRun: false });`,
      `    }`,
      `  }`,
      `  return { processed: matched.length, seed: ${seed + i} };`,
      `}`,
    );
  }
  return parts.join("\n");
}

function buildTypicalJsBatch(batchIdx: number, count: number): string[] {
  const out: string[] = [];
  for (let i = 0; i < count; i += 1) {
    out.push(buildJsScript(batchIdx * 1000 + i, 4));
  }
  return out;
}

function buildShellCommands(batchIdx: number, count: number): string[] {
  const out: string[] = [];
  for (let i = 0; i < count; i += 1) {
    const id = batchIdx * 1000 + i;
    const k = i % 6;
    if (k === 0) {
      out.push(
        `cd /Users/dev/project && RUST_LOG=debug cargo test -p core-lib --lib "case_${id}_$USER" -- --nocapture 2>&1 | rg -nE "FAIL|ERROR|${id}" | head -n 40 # check ${id}`,
      );
    } else if (k === 1) {
      out.push(
        `for f in src/pkg_${id}/*.ts; do [ -f "$f" ] && echo "checking $(basename "$f") \${#f}" && wc -l "$f"; done > /tmp/out_${id}.log 2>/dev/null`,
      );
    } else if (k === 2) {
      out.push(
        `sudo -u builder env CC=clang CFLAGS="-O2 -Wall" make --jobs=8 TARGET="build_${id}" 'all' && echo $((10 + ${id}))`,
      );
    } else if (k === 3) {
      out.push(
        `git log -n 25 --format="%h %an %s" origin/main..HEAD | awk -F' ' '{print $1}' && gh pr view ${80000 + id} --json number,title,statusCheckRollup`,
      );
    } else if (k === 4) {
      out.push(
        `cat <<'EOF_${id}' > /tmp/snippet_${id}.txt\nline one $HOME\nline two "quoted" ${id}\nEOF_${id}\nwc -c /tmp/snippet_${id}.txt`,
      );
    } else {
      out.push(
        `python3 -c 'import json, sys; print(json.dumps({"id": ${id}, "ok": True}))' <<< "input_${id}" 2>&1 | tee -a /tmp/run_${id}.txt`,
      );
    }
  }
  return out;
}

function buildLargeShellScript(seed: number): string {
  const lines: string[] = [
    `#!/usr/bin/env bash`,
    `set -euo pipefail # script ${seed}`,
    `export BUILD_ID="build-${seed}" WORKSPACE_DIR="/Users/dev/work/app"`,
  ];
  for (let i = 0; i < 45; i += 1) {
    lines.push(
      `if [ -d "$WORKSPACE_DIR/pkg_${i}" ]; then`,
      `  echo "Testing pkg_${i} ($(git rev-parse --short HEAD)) \${BUILD_ID:-default} count=$((i + ${seed}))"`,
      `  RUST_BACKTRACE=1 cargo test --package pkg_${i} --release -- --test-threads=4 2>&1 | rg -n "test result" | tee -a "/tmp/log_${seed}_${i}.txt"`,
      `fi`,
    );
  }
  lines.push(`cat <<-'EOF_PAYLOAD' > /tmp/payload_${seed}.json`);
  for (let i = 0; i < 120; i += 1) {
    lines.push(`\t{"index": ${i}, "seed": ${seed}, "status": "ok", "msg": "payload line ${i} with text"}`);
  }
  lines.push(`\tEOF_PAYLOAD`);
  lines.push(`echo "done ${seed}"`);
  return lines.join("\n");
}

const WARMUP = 6;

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
  console.log(`${name.padEnd(32)} median=${median.toFixed(3)}ms  mean=${mean.toFixed(3)}ms  (sink=${sink})`);
  return { name, medianMs: median, meanMs: mean, sink };
}

const TOTAL_BATCHES = WARMUP + 15;
// Pre-build unique batches for cold benchmarks so cache never interferes with cold timing.
const jsColdBatches = Array.from({ length: TOTAL_BATCHES }, (_, r) => buildTypicalJsBatch(r, 60));
const jsLargeBatches = Array.from({ length: TOTAL_BATCHES }, (_, r) => buildJsScript(r + 500, 42));
const jsWarmBatch = buildTypicalJsBatch(999, 60);

const shellColdBatches = Array.from({ length: TOTAL_BATCHES }, (_, r) => buildShellCommands(r, 120));
const shellLargeBatches = Array.from({ length: TOTAL_BATCHES }, (_, r) => buildLargeShellScript(r + 700));
const shellWarmBatch = buildShellCommands(888, 120);

const results = [
  bench("js_tokens.typical.cold", 15, (r) => {
    const scripts = jsColdBatches[r]!;
    let total = 0;
    for (let i = 0; i < scripts.length; i += 1) total += jsHighlightMod.jsTokens(scripts[i]!).length;
    return total;
  }),
  bench("js_tokens.large_20k.cold", 15, (r) => {
    return jsHighlightMod.jsTokens(jsLargeBatches[r]!).length;
  }),
  bench("js_tokens.typical.warm", 15, () => {
    let total = 0;
    for (let i = 0; i < jsWarmBatch.length; i += 1) total += jsHighlightMod.jsTokens(jsWarmBatch[i]!).length;
    return total;
  }),
  bench("shell_tokens.mixed.cold", 15, (r) => {
    const cmds = shellColdBatches[r]!;
    let total = 0;
    for (let i = 0; i < cmds.length; i += 1) total += shellHighlightMod.shellTokens(cmds[i]!).length;
    return total;
  }),
  bench("shell_tokens.heredoc_20k.cold", 15, (r) => {
    return shellHighlightMod.shellTokens(shellLargeBatches[r]!).length;
  }),
  bench("shell_tokens.mixed.warm", 15, () => {
    let total = 0;
    for (let i = 0; i < shellWarmBatch.length; i += 1)
      total += shellHighlightMod.shellTokens(shellWarmBatch[i]!).length;
    return total;
  }),
];

console.log(`JSON_SUMMARY ${JSON.stringify(results)}`);
