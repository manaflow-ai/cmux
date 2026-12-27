/// <reference types="bun" />
// l10n-allow-file: bench output labels, not shipped UI.
//
// Deterministic pure-Bun micro-suite measuring the shell command parsing & labeling hot paths:
//   1. shell_steps.cold.200       mainStep + stages across 200 unique realistic agent commands
//   2. command_said.cold.200      commandSaid + commandLine fallback across 200 unique finished tool calls
//   3. command_said.warm.500x4    commandSaid across 500 finished tool calls over 4 scroll/render passes
//   4. command_line.cold.200      cleanCommand + shortCommand across 200 unique commands
//   5. command_read.tray.80x20    commandRead across 80 subagent tray items over 20 renders
//   6. heredoc_script.duress.40   40 unique 16 KB inline heredoc/script commands (cold parse + label)
//
// Run on the CI fleet:
//   cd webviews && cmux-ci test -- "bun bench/command-labels.bench.ts"
// Or pass a source root for before/after A/B on the same host:
//   bun bench/command-labels.bench.ts [SRC_ROOT]

import { resolve } from "node:path";

const srcRoot = resolve(process.argv[2] ?? `${import.meta.dir}/../src`);
const shellSteps = await import(`${srcRoot}/agent-session/acpmux/conversation/shellSteps.ts`);
const commandActions = await import(`${srcRoot}/agent-session/acpmux/conversation/commandActions.ts`);
const shortCmd = await import(`${srcRoot}/agent-session/acpmux/conversation/shortCommand.ts`);
const commandRules = await import(`${srcRoot}/agent-session/acpmux/session-info/commandRules.ts`);
const i18n = await import(`${srcRoot}/agent-session/acpmux/i18n.ts`);

const t = i18n.translatorFor("en");

function buildColdCommands(count: number): string[] {
  const cmds: string[] = [];
  for (let i = 0; i < count; i += 1) {
    const kind = i % 10;
    if (kind === 0) {
      cmds.push(`cd /Users/dev/work/repo-${i} && git status --short --branch 2>&1 | head -n 40`);
    } else if (kind === 1) {
      cmds.push(
        `rg -n "handleRenderFrame_${i}" webviews/src/agent-session/acpmux --glob "*.ts" 2>/dev/null | head -80`,
      );
    } else if (kind === 2) {
      cmds.push(
        `export NODE_ENV=test; F=docs/reports/trace-${i}.json; cat "$F" | jq '.items[] | select(.ok == true)' | head -20`,
      );
    } else if (kind === 3) {
      cmds.push(
        `cd /repo && timeout 60 env RUST_LOG=info cargo test -p acpmux --lib test_case_${i} -- --nocapture 2>&1 | tail -40`,
      );
    } else if (kind === 4) {
      cmds.push(`gh pr checks ${88000 + i} -R manaflow-ai/cmux --watch 2>&1 | tail -n 20`);
    } else if (kind === 5) {
      cmds.push(
        `V=$(ls "captures/${i}/"*.mov); ffmpeg -y -i "$V" -vf fps=2 out_${i}.png 2>/dev/null | python3 -c "import sys\nfor line in sys.stdin:\n    print(line.strip())"`,
      );
    } else if (kind === 6) {
      cmds.push(
        `for f in src/mod_${i}_a.ts src/mod_${i}_b.ts src/mod_${i}_c.ts; do sed -n "1,120p" "$f"; done | head -100`,
      );
    } else if (kind === 7) {
      cmds.push(
        `python3 - <<'PY'\nimport json, pathlib\np = pathlib.Path("data/output_${i}.json")\nprint(len(p.read_text()))\nPY`,
      );
    } else if (kind === 8) {
      cmds.push(
        `cd ~/Projects/cmux && ./scripts/custom-deploy-tool-${i}.sh --env staging --region us-west-2 --retry 3 --tag v1.${i} 2>&1 | tail -n 50`,
      );
    } else {
      cmds.push(
        `ssh build-host-${i % 8} "cd /srv/work && git fetch origin && cargo build --release --bin worker-${i}" 2>&1 | tail -15`,
      );
    }
  }
  return cmds;
}

function buildHeredocDuress(count: number): string[] {
  const cmds: string[] = [];
  const filler = Array.from(
    { length: 220 },
    (_, line) => `items.append({"idx": ${line}, "label": "entry_${line}_status_ok", "note": "plain text without ext"})`,
  ).join("\n");
  for (let i = 0; i < count; i += 1) {
    if (i % 2 === 0) {
      cmds.push(
        `cd /repo/work-${i} && python3 - <<'EOF'\nimport json\n# process batch ${i}\nitems = []\n${filler}\ntarget = "reports/summary_${i}.jsonl"\nprint(target, len(items))\nEOF`,
      );
    } else {
      cmds.push(
        `python3 - reports/input_${i}.csv <<'PY'\n# already has file arg ${i}\nitems = []\n${filler}\nprint("done", len(items))\nPY`,
      );
    }
  }
  return cmds;
}

function buildTrayCommands(count: number): { command: string; description?: string }[] {
  const items: { command: string; description?: string }[] = [];
  for (let i = 0; i < count; i += 1) {
    const kind = i % 8;
    if (kind === 0) items.push({ command: `sleep ${30 + i * 5}` });
    else if (kind === 1) items.push({ command: `cd ~/x && gh pr merge ${88000 + i} -R manaflow-ai/cmux --squash` });
    else if (kind === 2) items.push({ command: `ssh worker-${i} "cd /srv/cmux && cargo test -p cmux-tui --lib"` });
    else if (kind === 3) items.push({ command: `cd /repo && git push origin lane/perf-test-${i}` });
    else if (kind === 4)
      items.push({ command: `env -u FOO timeout 120 bun test test/suite_${i}.test.ts 2>&1 | tail -20` });
    else if (kind === 5) items.push({ command: `python3 -c "import time; time.sleep(${60 + i})"; echo done` });
    else if (kind === 6) items.push({ command: `docker compose -f compose.${i}.yml up -d`, description: "boot" });
    else
      items.push({ command: `cd ~/Projects/cmux && ./scripts/verify-lane-${i}.sh --strict --jobs 4 2>&1 | head -30` });
  }
  return items;
}

const ROUNDS = Number(process.env.ROUNDS ?? 7);
const quantile = (sorted: readonly number[], q: number) =>
  sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))]!;

function bench(name: string, fn: (round: number) => number) {
  let sink = fn(-1);
  const samples: number[] = [];
  const cpu0 = process.cpuUsage();
  for (let r = 0; r < ROUNDS; r += 1) {
    const t0 = performance.now();
    sink += fn(r);
    samples.push(performance.now() - t0);
  }
  const cpu = process.cpuUsage(cpu0);
  const cpuMs = (cpu.user + cpu.system) / 1000;
  const sorted = [...samples].sort((a, b) => a - b);
  const p50 = quantile(sorted, 0.5);
  const p95 = quantile(sorted, 0.95);
  if (sink < 0) throw new Error("unreachable");
  return { name, p50, p95, cpuMs };
}

const coldRounds = Array.from({ length: ROUNDS + 1 }, (_, r) =>
  buildColdCommands(200).map((cmd) =>
    cmd.replace(/repo-|trace-|test_case_|output_|tool-|worker-/g, (m) => `${m}r${r}_`),
  ),
);
const warm500 = buildColdCommands(500).map((command, idx) => ({
  id: `tool-${idx}`,
  kind: "execute" as const,
  title: "Shell",
  command,
  status: "completed" as const,
  exitCode: 0,
}));
const tray80 = buildTrayCommands(80);
const heredocRounds = Array.from({ length: ROUNDS + 1 }, (_, r) =>
  buildHeredocDuress(40).map((cmd) => cmd.replace(/work-|batch |summary_|input_/g, (m) => `${m}r${r}_`)),
);

const results = [
  bench("shell_steps.cold.200", (r) => {
    const cmds = coldRounds[r + 1]!;
    let acc = 0;
    for (let i = 0; i < cmds.length; i += 1) {
      const m = shellSteps.mainStep(cmds[i]!);
      const s = shellSteps.stages(m.step);
      acc += s.length + m.bodies.length;
    }
    return acc;
  }),
  bench("command_said.cold.200", (r) => {
    const cmds = coldRounds[r + 1]!;
    let acc = 0;
    for (let i = 0; i < cmds.length; i += 1) {
      const cmd = cmds[i]!;
      const tool = {
        id: `t-${r}-${i}`,
        kind: "execute",
        title: "Shell",
        command: cmd,
        status: "completed",
        exitCode: 0,
      };
      const said = commandActions.commandSaid(t, tool as never);
      const label = said ?? commandActions.commandLine(cmd, "cleaned", true);
      acc += label.length;
    }
    return acc;
  }),
  bench("command_said.warm.500x4", () => {
    let acc = 0;
    for (let pass = 0; pass < 4; pass += 1) {
      for (let i = 0; i < warm500.length; i += 1) {
        const tool = warm500[i]!;
        const said = commandActions.commandSaid(t, tool as never);
        const label = said ?? commandActions.commandLine(tool.command, "cleaned", true);
        acc += label.length;
      }
    }
    return acc;
  }),
  bench("command_line.cold.200", (r) => {
    const cmds = coldRounds[r + 1]!;
    let acc = 0;
    for (let i = 0; i < cmds.length; i += 1) {
      acc += commandActions.cleanCommand(cmds[i]!).length + shortCmd.shortCommand(cmds[i]!, 80).length;
    }
    return acc;
  }),
  bench("command_read.tray.80x20", () => {
    let acc = 0;
    for (let frame = 0; frame < 20; frame += 1) {
      for (let i = 0; i < tray80.length; i += 1) {
        acc += commandRules.commandRead(t, tray80[i]!).label.length;
      }
    }
    return acc;
  }),
  bench("heredoc_script.duress.40", (r) => {
    const cmds = heredocRounds[r + 1]!;
    let acc = 0;
    for (let i = 0; i < cmds.length; i += 1) {
      const cmd = cmds[i]!;
      const tool = {
        id: `h-${r}-${i}`,
        kind: "execute",
        title: "Shell",
        command: cmd,
        status: "completed",
        exitCode: 0,
      };
      const said = commandActions.commandSaid(t, tool as never);
      acc += (said ?? "").length;
    }
    return acc;
  }),
];

if (process.env.JSON_OUT === "1") {
  console.log(JSON.stringify(results));
} else {
  for (const r of results) {
    console.log(
      `${r.name.padEnd(28)} p50=${r.p50.toFixed(3)} ms  p95=${r.p95.toFixed(3)} ms  cpu=${r.cpuMs.toFixed(1)} ms`,
    );
  }
}
