/// <reference types="bun" />
// l10n-allow-file: bench output labels, not shipped UI.
//
// Deterministic pure-Bun micro-suite measuring transcript tool-call classification,
// POSIX shell message/command parsing, and dispatch/agent-message/who-else extraction:
//   1. tool_groups.cold.200         toolGroups() across 200 unique realistic turn tool calls
//   2. recorded_body.cold.200       recordedMessageBodyChanges() across 200 unique shell commands
//   3. shell_commands.lexer.200     shellCommands() across 200 complex shell commands
//   4. shell_commands.heredoc_16k   shellCommands() across 40 unique 16 KB heredoc / quoted commands
//   5. acpmux_sends.acp.200         acpmuxSendCalls() across 200 commands mentioning "acp"
//   6. command_message.quoted.200   commandMessage() across 200 unique quoted shell commands
//   7. dispatch_call.json_20k.100   dispatchCall() across 100 tool calls with 20 KB JSON outputs
//   8. who_else.shell_cold.200      whoElseCall() across 200 realistic shell commands
//   9. command_work_label.subst.100 commandWorkLabel() across 100 substitution-heavy commands
//
// Run on the CI fleet:
//   cd webviews && cmux-ci test -- "bun bench/tool-classify.bench.ts"
// Or pass a source root for exact before/after A/B on the same host:
//   bun bench/tool-classify.bench.ts [SRC_ROOT]

import { resolve } from "node:path";

const srcRoot = resolve(process.argv[2] ?? `${import.meta.dir}/../src`);
const acpmuxSends = await import(`${srcRoot}/agent-session/acpmux/conversation/acpmuxSends.ts`);
const agentMessages = await import(`${srcRoot}/agent-session/acpmux/conversation/agentMessages.ts`);
const dispatchCalls = await import(`${srcRoot}/agent-session/acpmux/conversation/dispatchCalls.ts`);
const whoElseCalls = await import(`${srcRoot}/agent-session/acpmux/conversation/whoElseCalls.ts`);
const toolGroupsMod = await import(`${srcRoot}/agent-session/acpmux/conversation/toolGroups.ts`);
const commandWorkLabelMod = await import(`${srcRoot}/agent-session/acpmux/session-info/commandWorkLabel.ts`);

type Activity = {
  kind: "tool";
  text: string;
  tool: {
    id: string;
    title: string;
    kind: string;
    status: "completed" | "in_progress" | "failed";
    command?: string;
    inputSummary?: string;
    output?: string;
    exitCode?: number;
    startedAt?: number;
    endedAt?: number;
  };
};

function makeJsonPayload(seed: number, entries: number): string {
  const items: Array<Record<string, unknown>> = [];
  for (let i = 0; i < entries; i += 1) {
    items.push({
      number: 88000 + seed * 100 + i,
      title: `perf(webviews): optimize hot path segment ${seed}-${i} for streaming transcript`,
      headRefName: `lane/perf-segment-${seed}-${i}`,
      state: "OPEN",
      author: { login: `dev-${i % 12}` },
      files: [`webviews/src/mod_${i % 20}.ts`, `webviews/src/mod_${i % 20}.test.ts`],
      additions: (i * 17) % 300,
      deletions: (i * 7) % 120,
    });
  }
  return JSON.stringify({ repository: "manaflow-ai/cmux", total: entries, pullRequests: items });
}

const BIG_JSON_OUTPUTS = Array.from({ length: 100 }, (_, i) => makeJsonPayload(i, 65));

function buildQuotedShellCommands(count: number): string[] {
  const cmds: string[] = [];
  for (let i = 0; i < count; i += 1) {
    const k = i % 10;
    if (k === 0) {
      cmds.push(
        `cd ~/Projects/cmux && rg -n "handleFrame_${i}" webviews/src/agent-session --glob "*.ts" 2>&1 | head -n 40`,
      );
    } else if (k === 1) {
      cmds.push(`git commit -m "perf(webviews): batch layout measurement pass ${i}" --no-verify 2>&1 | tail -n 10`);
    } else if (k === 2) {
      cmds.push(
        `export NODE_ENV=test; F="docs/reports/run-${i}.json"; cat "$F" | jq '.items[] | select(.ok == true)' | head -20`,
      );
    } else if (k === 3) {
      cmds.push(
        `cd /repo && timeout 60 env RUST_LOG=info cargo test -p cmux-core --lib case_${i} -- --nocapture 2>&1 | tail -40`,
      );
    } else if (k === 4) {
      cmds.push(`gh pr view ${88000 + i} -R manaflow-ai/cmux --json number,title,statusCheckRollup,mergeStateStatus`);
    } else if (k === 5) {
      cmds.push(
        `python3 -c 'import json, sys; data = json.load(open("data_${i}.json")); print(len(data["rows"]))' 2>/dev/null`,
      );
    } else if (k === 6) {
      cmds.push(`for f in src/a_${i}.ts src/b_${i}.ts src/c_${i}.ts; do sed -n "1,120p" "$f"; done | head -100`);
    } else if (k === 7) {
      cmds.push(
        `ssh build-box-${i % 4} "cd /srv/work && git fetch origin && bun test src/suite_${i}.test.ts" 2>&1 | tail -20`,
      );
    } else if (k === 8) {
      cmds.push(`tell-coordinator --from lane-${i} "finished benchmark pass ${i} cleanly"`);
    } else {
      cmds.push(`echo '{"msg":"done ${i}"}' >> /tmp/coordinator-inbox/lead-${i}.jsonl`);
    }
  }
  return cmds;
}

function buildComplexLexerCommands(count: number): string[] {
  const cmds: string[] = [];
  for (let i = 0; i < count; i += 1) {
    const k = i % 8;
    if (k === 0) {
      cmds.push(`cd /repo/work-${i} && git status --short 2>&1 | grep -v "^??" | head -n 50`);
    } else if (k === 1) {
      cmds.push(
        `acpmux send --no-wait --from coord lane-${i} "Please inspect webviews/src/mod_${i}.ts and report before/after p50/p95 numbers." 2>&1 | tail -1`,
      );
    } else if (k === 2) {
      cmds.push(
        `cat > /tmp/brief-${i}.md <<'EOF'\nTask ${i}: Audit hot path\nTarget: webviews/src/file_${i}.ts\nBudget: < 1.0 ms p95\nEOF`,
      );
    } else if (k === 3) {
      cmds.push(
        `SHA=$(git rev-parse HEAD); BRANCH=$(git branch --show-current); cmux-ci test --ref "$SHA" --branch "$BRANCH" -- "bun test suite_${i}.test.ts"`,
      );
    } else if (k === 4) {
      cmds.push(
        `reach box-${i % 4} 'acpmux send --no-wait worker-${i} "syncing status for item ${i} with $HOME/path"' 2>&1 | tail -1`,
      );
    } else if (k === 5) {
      cmds.push(
        `env RUST_LOG=warn timeout 30 cargo test -p acpmux --test router_${i} -- --nocapture 1>/tmp/out_${i}.log 2>&1`,
      );
    } else if (k === 6) {
      cmds.push(`for w in w1 w2 w3 w4; do acpmux send --no-wait "$w" "$(cat "/tmp/brief-${i}-$w.md")"; done`);
    } else {
      cmds.push(`python3 - <<EOF\nimport os\nval = "${i}"\nprint("item", val, "ok")\nEOF`);
    }
  }
  return cmds;
}

function buildHeredoc16kCommands(count: number): string[] {
  const filler = Array.from(
    { length: 220 },
    (_, line) =>
      `  line_${line}: verifying invariant_check_${line} across webviews/src/agent-session/acpmux/module_${line % 16}.ts with ok=true`,
  ).join("\n");
  const cmds: string[] = [];
  for (let i = 0; i < count; i += 1) {
    if (i % 2 === 0) {
      cmds.push(`cat > /tmp/message-brief-${i}.md <<'EOF'\n# Brief ${i}\n${filler}\nEOF`);
    } else {
      cmds.push(`acpmux send --no-wait lane-${i} "Brief ${i}:\n${filler}" 2>&1 | tail -1`);
    }
  }
  return cmds;
}

function buildAcpCommands(count: number): string[] {
  const cmds: string[] = [];
  for (let i = 0; i < count; i += 1) {
    const k = i % 4;
    if (k === 0) {
      cmds.push(`cd /repo && cargo test -p acpmux --lib test_route_${i} -- --nocapture 2>&1 | tail -n 40`);
    } else if (k === 1) {
      cmds.push(`rg -n "acpmux_row_${i}" webviews/src/agent-session/acpmux --glob "*.ts" 2>/dev/null | head -n 50`);
    } else if (k === 2) {
      cmds.push(
        `acpmux send --no-wait --from lead lane-${i} "Run full verification for PR #${89000 + i} and report p50/p95." 2>&1 | tail -1`,
      );
    } else {
      cmds.push(`for t in a b c d; do acpmux send --no-wait "$t" "wave ${i} task for $t"; done`);
    }
  }
  return cmds;
}

function buildSubstCommands(count: number): string[] {
  const cmds: string[] = [];
  for (let i = 0; i < count; i += 1) {
    if (i % 2 === 0) {
      cmds.push(
        `SHA=$(git rev-parse HEAD); TAG=$(date +%Y%m%d); cmux-ci test --ref "$SHA" --tag "$TAG" -- "bun test case_${i}.test.ts"`,
      );
    } else {
      cmds.push(
        `while [ -n "$(pgrep -f worker_${i})" ]; do sleep 5; done; git fetch origin; git status --short; echo "done $(date +%H:%M)"`,
      );
    }
  }
  return cmds;
}

function buildToolGroupItems(count: number): Activity[] {
  const quoted = buildQuotedShellCommands(count);
  const acp = buildAcpCommands(count);
  const items: Activity[] = [];
  for (let i = 0; i < count; i += 1) {
    const kindMod = i % 6;
    if (kindMod === 0) {
      items.push({
        kind: "tool",
        text: "Bash",
        tool: {
          id: `t-sh-${i}`,
          title: "Bash",
          kind: "execute",
          status: "completed",
          command: quoted[i]!,
          output: i % 12 === 0 ? BIG_JSON_OUTPUTS[i % BIG_JSON_OUTPUTS.length]! : `ok line ${i}\n`,
          exitCode: 0,
          startedAt: i * 10 + 1,
          endedAt: i * 10 + 5,
        },
      });
    } else if (kindMod === 1) {
      items.push({
        kind: "tool",
        text: "Bash",
        tool: {
          id: `t-acp-${i}`,
          title: "Bash",
          kind: "execute",
          status: "completed",
          command: acp[i]!,
          output: `sent queued id=d-${i} to=lane-${i}`,
          exitCode: 0,
          startedAt: i * 10 + 1,
          endedAt: i * 10 + 5,
        },
      });
    } else if (kindMod === 2) {
      items.push({
        kind: "tool",
        text: "Read",
        tool: {
          id: `t-read-${i}`,
          title: "Read",
          kind: "read",
          status: "completed",
          inputSummary: JSON.stringify({ file_path: `/repo/webviews/src/file_${i}.ts`, offset: 1, limit: 200 }),
          output: BIG_JSON_OUTPUTS[i % BIG_JSON_OUTPUTS.length]!,
          startedAt: i * 10 + 1,
          endedAt: i * 10 + 2,
        },
      });
    } else if (kindMod === 3) {
      items.push({
        kind: "tool",
        text: "Bash",
        tool: {
          id: `t-cat-${i}`,
          title: "Bash",
          kind: "execute",
          status: "completed",
          command: `cat > /tmp/msg-${i}.md <<'EOF'\nBody line for ${i}\nEOF`,
          output: "",
          exitCode: 0,
          startedAt: i * 10 + 1,
          endedAt: i * 10 + 3,
        },
      });
    } else if (kindMod === 4) {
      items.push({
        kind: "tool",
        text: "Bash",
        tool: {
          id: `t-send-${i}`,
          title: "Bash",
          kind: "execute",
          status: "completed",
          command: `acpmux send --no-wait lane-${i} - < /tmp/msg-${i - 1}.md`,
          output: `sent queued id=s-${i} to=lane-${i}`,
          exitCode: 0,
          startedAt: i * 10 + 4,
          endedAt: i * 10 + 6,
        },
      });
    } else {
      items.push({
        kind: "tool",
        text: "Edit",
        tool: {
          id: `t-edit-${i}`,
          title: "Edit",
          kind: "edit",
          status: "completed",
          inputSummary: JSON.stringify({
            file_path: `/repo/webviews/src/mod_${i}.ts`,
            old_string: "a",
            new_string: "b",
          }),
          output: "ok",
          startedAt: i * 10 + 1,
          endedAt: i * 10 + 3,
        },
      });
    }
  }
  return items;
}

const quoted200 = buildQuotedShellCommands(200);
const lexer200 = buildComplexLexerCommands(200);
const heredoc40 = buildHeredoc16kCommands(40);
const acp200 = buildAcpCommands(200);
const subst100 = buildSubstCommands(100);
const baseToolItems = buildToolGroupItems(200);

function cloneActivities(items: readonly Activity[]): Activity[] {
  return items.map((item) => ({ ...item, tool: { ...item.tool } }));
}

function buildDispatchItems(count: number): Activity[] {
  return Array.from({ length: count }, (_, i) => ({
    kind: "tool",
    text: i % 20 === 0 ? "acpmux dispatch" : "Bash",
    tool: {
      id: `disp-${i}`,
      title: i % 20 === 0 ? "mcp__acpmux__dispatch" : i % 2 === 0 ? "Bash" : "Read",
      kind: i % 2 === 0 ? "execute" : "read",
      status: "completed",
      command: i % 2 === 0 ? `gh pr list --json number,title --limit 65 # ${i}` : undefined,
      inputSummary:
        i % 20 === 0
          ? JSON.stringify({ to: `lane-${i}`, title: `Task ${i}`, brief: "Run benchmark" })
          : JSON.stringify({ command: `gh pr list --limit ${i}`, description: "List open PRs" }),
      output:
        i % 20 === 0
          ? JSON.stringify({ status: "dispatched", briefId: `brief-${i}` })
          : BIG_JSON_OUTPUTS[i % BIG_JSON_OUTPUTS.length]!,
      exitCode: 0,
    },
  }));
}

const dispatchTemplateItems = buildDispatchItems(100);

const quantile = (sorted: readonly number[], q: number) =>
  sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))]!;

function bench<T>(
  name: string,
  rounds: number,
  fn: (input: T) => number,
  prepare: () => T = () => undefined as T,
): { name: string; p50: number; p95: number; sink: number } {
  let sink = 0;
  for (let w = 0; w < 3; w += 1) sink += fn(prepare());
  const times: number[] = [];
  for (let r = 0; r < rounds; r += 1) {
    const input = prepare();
    const t0 = performance.now();
    sink += fn(input);
    times.push(performance.now() - t0);
  }
  times.sort((a, b) => a - b);
  const p50 = quantile(times, 0.5);
  const p95 = quantile(times, 0.95);
  console.log(`${name.padEnd(34)} p50=${p50.toFixed(4)} ms  p95=${p95.toFixed(4)} ms  n=${rounds}  sink=${sink}`);
  return { name, p50, p95, sink };
}

let nonce = 0;

const results = [
  bench(
    "tool_groups.cold.200",
    15,
    (fresh) => toolGroupsMod.toolGroups(fresh as never).length,
    () => {
      const runId = ++nonce;
      const fresh = cloneActivities(baseToolItems);
      for (let i = 0; i < fresh.length; i += 1) {
        const tool = fresh[i]!.tool;
        if (tool.command) tool.command = `${tool.command} #${runId}`;
      }
      return fresh;
    },
  ),

  bench("recorded_body.cold.200", 25, () => {
    let n = 0;
    for (let i = 0; i < quoted200.length; i += 1) {
      n += acpmuxSends.recordedMessageBodyChanges(quoted200[i]!).length;
    }
    return n;
  }),

  bench("shell_commands.lexer.200", 25, () => {
    let n = 0;
    for (let i = 0; i < lexer200.length; i += 1) {
      n += acpmuxSends.shellCommands(lexer200[i]!).length;
    }
    return n;
  }),

  bench("shell_commands.heredoc_16k", 15, () => {
    let n = 0;
    for (let i = 0; i < heredoc40.length; i += 1) {
      n += acpmuxSends.shellCommands(heredoc40[i]!).length;
    }
    return n;
  }),

  bench("acpmux_sends.acp.200", 25, () => {
    let n = 0;
    for (let i = 0; i < acp200.length; i += 1) {
      const res = acpmuxSends.acpmuxSendCalls({
        id: `a-${i}`,
        title: "Bash",
        kind: "execute",
        status: "completed",
        command: acp200[i]!,
        output: "queued",
      } as never);
      if (res) n += res.length;
    }
    return n;
  }),

  bench("command_message.quoted.200", 25, () => {
    const runId = ++nonce;
    let n = 0;
    for (let i = 0; i < quoted200.length; i += 1) {
      if (agentMessages.commandMessage(`${quoted200[i]!} #${runId}`)) n += 1;
    }
    return n;
  }),

  bench(
    "dispatch_call.json_20k.100",
    25,
    (items) => {
      let n = 0;
      for (let i = 0; i < items.length; i += 1) {
        if (dispatchCalls.dispatchCall(items[i]! as never)) n += 1;
      }
      return n;
    },
    () => cloneActivities(dispatchTemplateItems),
  ),

  bench("who_else.shell_cold.200", 25, () => {
    let n = 0;
    for (let i = 0; i < quoted200.length; i += 1) {
      if (
        whoElseCalls.whoElseCall({
          kind: "tool",
          text: "Bash",
          tool: {
            id: `w-${i}`,
            title: "Bash",
            kind: "execute",
            status: "completed",
            command: quoted200[i]!,
            output: "ok",
          },
        } as never)
      )
        n += 1;
    }
    return n;
  }),

  bench("command_work_label.subst.100", 25, () => {
    let n = 0;
    for (let i = 0; i < subst100.length; i += 1) {
      const label = commandWorkLabelMod.commandWorkLabel(subst100[i]!);
      if (label) n += label.length;
    }
    return n;
  }),
];

console.log(`JSON_SUMMARY=${JSON.stringify(results)}`);
