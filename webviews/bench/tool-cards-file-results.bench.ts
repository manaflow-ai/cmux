/// <reference types="bun" />
// l10n-allow-file: bench output labels, not shipped UI.
//
// Deterministic pure-Bun micro-suite measuring Wave 18A transcript tool-card classification,
// forum shell/MCP parsing, subsession & agent call extraction, file read/search result parsing,
// and end-to-end toolGroups() grouping:
//   1. forum_shell.non_forum.200     forumCommand() across 200 realistic non-forum shell commands (quoted + 16KB heredocs)
//   2. forum_shell.matching.cold     forumShellCall() across 80 unique matching agent-forum commands (text + JSON + piped)
//   3. forum_shell.matching.warm     forumShellCall() re-read on same 80 Tool snapshots (streaming/render cache)
//   4. forum_mcp.mixed.cold          forumCall() across 200 unique mixed MCP & non-MCP tool calls (with plain-text outputs)
//   5. forum_mcp.mixed.warm          forumCall() re-read on same 200 Tool snapshots
//   6. subsession_call.mixed.cold    subsessionCall() across 160 unique Claude text / Codex structured / wait_for_sessions calls
//   7. subsession_call.mixed.warm    subsessionCall() re-read on same 160 Tool snapshots
//   8. agent_call.mixed.cold         agentCall() across 160 unique Agent/Task + non-Agent calls with 10KB reports & trailers
//   9. agent_call.mixed.warm         agentCall() re-read on same 160 Tool snapshots
//  10. file_results.read_1000        readPeek() across 1,000-line Claude arrow-numbered & tab-numbered reads
//  11. file_results.search_1000      searchResult() across 1,000-line rg path:line:text, --heading, count & glob outputs
//  12. file_card.warm.100            fileCard() re-read across 100 Read/Grep Tool snapshots (ToolRow + chatFind)
//  13. tool_groups.turn_200.cold     toolGroups(items, "card") across 200 unique mixed turn tool calls
//  14. tool_groups.turn_200.warm     toolGroups(items, "card") re-read on same 200 turn tool calls
//
// Run on the CI fleet:
//   cd webviews && cmux-ci test -- "bun bench/tool-cards-file-results.bench.ts"
// Or pass a source root for exact before/after A/B on the same host:
//   bun bench/tool-cards-file-results.bench.ts [SRC_ROOT]

import { resolve } from "node:path";

const srcRoot = resolve(process.argv[2] ?? `${import.meta.dir}/../src`);
const forumShellMod = await import(`${srcRoot}/agent-session/acpmux/conversation/forumShellCalls.ts`);
const forumCallsMod = await import(`${srcRoot}/agent-session/acpmux/conversation/forumCalls.ts`);
const subsessionMod = await import(`${srcRoot}/agent-session/acpmux/conversation/subsessionCalls.ts`);
const agentCallsMod = await import(`${srcRoot}/agent-session/acpmux/conversation/agentCalls.ts`);
const fileResultsMod = await import(`${srcRoot}/agent-session/acpmux/conversation/fileResults.ts`);
const mcpCallsMod = await import(`${srcRoot}/agent-session/acpmux/conversation/mcpCalls.ts`);
const toolGroupsMod = await import(`${srcRoot}/agent-session/acpmux/conversation/toolGroups.ts`);

type Tool = {
  id: string;
  title: string;
  kind?: string;
  status: "pending" | "in_progress" | "completed" | "failed";
  command?: string;
  inputSummary?: string;
  output?: string;
  exitCode?: number;
  startedAt?: number;
  endedAt?: number;
  locations?: string[];
};

type Activity = {
  kind: "tool" | "thought";
  text: string;
  tool?: Tool;
};

// ---- Fixtures ----

const HEREDOC_BODY = Array.from(
  { length: 240 },
  (_, i) => `  line_${i}: const value_${i} = "payload with quotes \\"ok\\" and tokens ${i * 17}";`,
).join("\n");

function buildNonForumCommands(count: number): string[] {
  const cmds: string[] = [];
  for (let i = 0; i < count; i += 1) {
    const k = i % 8;
    if (k === 0) {
      cmds.push(
        `cd /Users/cmux/work/cmux && rg -n "handleToolGroup_${i}" webviews/src/agent-session --glob "*.ts" 2>&1 | head -n 40`,
      );
    } else if (k === 1) {
      cmds.push(`git commit -m "perf(webviews): wave 18a bench case ${i} with quotes and flags" --no-verify 2>&1`);
    } else if (k === 2) {
      cmds.push(`cat <<'EOF' > /tmp/script_${i}.ts\n${HEREDOC_BODY}\nEOF`);
    } else if (k === 3) {
      cmds.push(
        `python3 -c 'import json, sys; rows = [{"id": i, "v": i * 3} for i in range(100)]; print(json.dumps(rows))' | head -n 20`,
      );
    } else if (k === 4) {
      cmds.push(
        `cd /repo && timeout 60 env RUST_LOG=info cargo test -p cmux-core --lib test_case_${i} -- --nocapture 2>&1 | tail -40`,
      );
    } else if (k === 5) {
      cmds.push(`gh pr view ${89000 + i} -R manaflow-ai/cmux --json number,title,statusCheckRollup,mergeStateStatus`);
    } else if (k === 6) {
      cmds.push(`bun test webviews/src/agent-session/acpmux/conversation/toolGroups.test.ts --filter "case ${i}"`);
    } else {
      cmds.push(
        `export FOO="bar_${i}"; cd /repo && git diff --stat origin/feat-cmux-next -- webviews/src/agent-session/acpmux/conversation/`,
      );
    }
  }
  return cmds;
}

const FORUM_SEARCH_TEXT = Array.from(
  { length: 35 },
  (_, i) =>
    `${i % 3 === 0 ? "hosted" : ""}#${24000 + i} [finding, open] Cache invalidation stalls lane build ${i}  (2026-12-20)\n    Snippet explaining the stall in detail for thread ${i} with extra context.`,
).join("\n");

const FORUM_SHOW_TEXT = [
  "#24871 [finding, open] Compile pool drains in 40 s when a lane pushes twice  (2026-12-21)",
  "  https://github.com/manaflow-ai/cmuxterm-hq/issues/24871  by dev-a, labels: fleet",
  "",
  "Two pushes inside a minute drain the Linux compile pool.",
  "Root cause is the stale reservation key surviving cancel.",
  "Third summary line describing the exact reproduction.",
  "Fourth body line after BODY_LINES limit.",
  ...Array.from({ length: 18 }, (_, i) => `--- dev-${i} 2026-12-21\nReply body line ${i} discussing the fix.`),
].join("\n");

const FORUM_SEARCH_JSON = JSON.stringify({
  hits: Array.from({ length: 25 }, (_, i) => ({
    number: 400 + i,
    source: i % 2 === 0 ? "hosted" : "hq",
    title: `Forum JSON thread hit ${i}`,
    kind: "finding",
    state: "open",
    url: `https://forum.example.com/t/${400 + i}`,
    snippet: `Summary snippet for JSON hit ${i}`,
    updated_at: "2026-12-22T01:02:03Z",
  })),
});

function buildMatchingForumTools(count: number): Tool[] {
  const out: Tool[] = [];
  for (let i = 0; i < count; i += 1) {
    const k = i % 5;
    if (k === 0) {
      out.push({
        id: `fs-${i}`,
        title: "Run",
        kind: "execute",
        status: "completed",
        command: `cd /repo && timeout 30 agent-forum search "compile pool ${i}" | head -n 40`,
        output: FORUM_SEARCH_TEXT,
        exitCode: 0,
      });
    } else if (k === 1) {
      out.push({
        id: `fs-${i}`,
        title: "Run",
        kind: "execute",
        status: "completed",
        command: `agent-forum show #${24871 + (i % 7)}`,
        output: FORUM_SHOW_TEXT,
        exitCode: 0,
      });
    } else if (k === 2) {
      out.push({
        id: `fs-${i}`,
        title: "Run",
        kind: "execute",
        status: "completed",
        command: `agent-forum search --json "cache ${i}"`,
        output: FORUM_SEARCH_JSON,
        exitCode: 0,
      });
    } else if (k === 3) {
      out.push({
        id: `fs-${i}`,
        title: "Run",
        kind: "execute",
        status: "completed",
        command: `agent-forum post "Finding ${i}" --kind finding --body - <<'EOF'\nLine 1 of post ${i}\nLine 2 of post ${i}\nEOF`,
        output: `posted #${25000 + i}: Finding ${i}\n  https://github.com/manaflow-ai/cmuxterm-hq/issues/${25000 + i}\n`,
        exitCode: 0,
      });
    } else {
      out.push({
        id: `fs-${i}`,
        title: "Run",
        kind: "execute",
        status: "failed",
        command: `agent-forum reply #24871 "Update ${i}"`,
        output: `warning: retrying\nagent-forum: the hosted forum did not answer (timed out after 10 s)\n`,
        exitCode: 1,
      });
    }
  }
  return out;
}

function buildForumMcpTools(count: number): Array<{ tool: Tool; named: ReturnType<typeof mcpCallsMod.mcpCall> }> {
  const out: Array<{ tool: Tool; named: ReturnType<typeof mcpCallsMod.mcpCall> }> = [];
  for (let i = 0; i < count; i += 1) {
    const k = i % 5;
    let tool: Tool;
    if (k === 0) {
      tool = {
        id: `fm-${i}`,
        title: "mcp__cmux-forum__search",
        kind: "other",
        status: "completed",
        inputSummary: JSON.stringify({ query: `cargo cache ${i}` }),
        output: JSON.stringify({
          content: [
            {
              type: "text",
              text: JSON.stringify({
                forum: "search",
                query: `cargo cache ${i}`,
                hits: [
                  { number: 198, title: "Cargo cache eviction", space: "fleet", state: "open", comments: 4 },
                  { number: 176, title: "S3 cache hit rate", space: "fleet", state: "answered", comments: 2 },
                ],
              }),
            },
          ],
        }),
      };
    } else if (k === 1) {
      tool = {
        id: `fm-${i}`,
        title: "mcp__cmux-forum__post",
        kind: "other",
        status: "failed",
        inputSummary: JSON.stringify({ title: `Issue ${i}`, space: "fleet", body: "details" }),
        output: `The hosted forum is not set up on this machine (attempt ${i})\nSee docs/forum.md`,
      };
    } else if (k === 2) {
      tool = {
        id: `fm-${i}`,
        title: "Read",
        kind: "read",
        status: "completed",
        inputSummary: JSON.stringify({ file_path: `/repo/src/file_${i}.ts` }),
        output: `1→export const x = ${i};`,
      };
    } else if (k === 3) {
      tool = {
        id: `fm-${i}`,
        title: "mcp__github__get_pull_request",
        kind: "other",
        status: "completed",
        inputSummary: JSON.stringify({ owner: "manaflow-ai", repo: "cmux", pull_number: 89000 + i }),
        output: `PR #${89000 + i}: open`,
      };
    } else {
      tool = {
        id: `fm-${i}`,
        title: `cmux-forum.reply`,
        kind: "other",
        status: "completed",
        inputSummary: JSON.stringify({ thread: 198, body: `Confirmed fix ${i}` }),
        output: `Plain text non-JSON response ${i}`,
      };
    }
    out.push({ tool, named: mcpCallsMod.mcpCall(tool) });
  }
  return out;
}

function buildSubsessionTools(count: number): Array<{ tool: Tool; named: ReturnType<typeof mcpCallsMod.mcpCall> }> {
  const out: Array<{ tool: Tool; named: ReturnType<typeof mcpCallsMod.mcpCall> }> = [];
  for (let i = 0; i < count; i += 1) {
    const k = i % 5;
    let tool: Tool;
    if (k === 0) {
      tool = {
        id: `ss-${i}`,
        title: "mcp__cmux-subsessions__start_session",
        kind: "other",
        status: "completed",
        inputSummary: JSON.stringify({ name: `worker-${i}`, prompt: `Investigate module ${i}`, model: "opus" }),
        output: `Started sub-session worker-${i} (sessionId 0199c-child-${i}, depth 1). It is running in the background.`,
      };
    } else if (k === 1) {
      tool = {
        id: `ss-${i}`,
        title: "mcp__cmux-subsessions__send_message",
        kind: "other",
        status: "completed",
        inputSummary: JSON.stringify({ sessionId: `0199c-child-${i}`, text: `Check edge case ${i}` }),
        output: `Queued behind its running turn (position ${(i % 3) + 1}, 3 queued): it reads it when that turn ends.`,
      };
    } else if (k === 2) {
      const waitPayload = JSON.stringify({
        timedOut: i % 2 === 0,
        sessions: Array.from({ length: 6 }, (_, s) => ({
          sessionId: `0199c-child-${i}-${s}`,
          shortName: `lane-${s}`,
          state: s % 3 === 0 ? "idle" : s % 3 === 1 ? "working" : "input",
          waitingOn: s % 3 === 2 ? "question" : undefined,
          doing: s % 3 === 2 ? "Waiting for the user to answer, in the app: Proceed?" : "Running tests",
          lastReply: s % 3 === 0 ? `Completed check ${s}` : undefined,
          harness: s % 2 === 0 ? "claude" : "codex",
        })),
      });
      tool = {
        id: `ss-${i}`,
        title: "mcp__cmux__subsessions_wait_for_sessions",
        kind: "other",
        status: "completed",
        inputSummary: JSON.stringify({ sessionIds: [`0199c-child-${i}-0`] }),
        output: `Still running after 45 s; 2 of 6 finished.\n${waitPayload}`,
      };
    } else if (k === 3) {
      tool = {
        id: `ss-${i}`,
        title: "cmux-subsessions.start_session call",
        kind: "execute",
        status: "completed",
        inputSummary: JSON.stringify({
          server: "cmux-subsessions",
          tool: "start_session",
          arguments: { name: `codex-${i}`, prompt: `Run suite ${i}` },
        }),
        output: JSON.stringify({
          content: [{ type: "text", text: `Started sub-session codex-${i} (sessionId 0199d-${i}, depth 1).` }],
          structuredContent: { sessionId: `0199d-${i}`, shortName: `codex-${i}`, harness: "codex" },
          isError: false,
        }),
      };
    } else {
      tool = {
        id: `ss-${i}`,
        title: "mcp__cmux__workspace_list",
        kind: "other",
        status: "completed",
        inputSummary: "{}",
        output: `{"workspaces":[]}`,
      };
    }
    out.push({ tool, named: mcpCallsMod.mcpCall(tool) });
  }
  return out;
}

const LONG_AGENT_REPORT = Array.from(
  { length: 140 },
  (_, i) => `Finding ${i}: Checked webviews/src/module_${i}.ts — all invariants hold and latency is under 1 ms.`,
).join("\n");

function buildAgentTools(count: number): Tool[] {
  const out: Tool[] = [];
  for (let i = 0; i < count; i += 1) {
    const k = i % 3;
    if (k === 0) {
      out.push({
        id: `ag-${i}`,
        title: `Agent: Inspect subsystem ${i}`,
        kind: "think",
        status: "completed",
        inputSummary: JSON.stringify({
          description: `Inspect subsystem ${i}`,
          prompt: `Audit hot path ${i} and report findings.`,
          subagent_type: "Explore",
        }),
        output: `${LONG_AGENT_REPORT}\nagentId: a39e817af38ddf${i}\nworktreePath: /repo/.wt/lane-${i}\n<usage>total_tokens: ${15000 + i}\ntool_uses: 12\nduration_ms: 42000</usage>\n`,
      });
    } else if (k === 1) {
      out.push({
        id: `ag-${i}`,
        title: "Task",
        kind: "other",
        status: "completed",
        inputSummary: JSON.stringify({
          description: `Verify docs ${i}`,
          prompt: `Check docs/section-${i}.md`,
        }),
        output: `${LONG_AGENT_REPORT}\n`,
      });
    } else {
      out.push({
        id: `ag-${i}`,
        title: "Ask",
        kind: "other",
        status: "completed",
        inputSummary: JSON.stringify({ question: `Proceed with ${i}?` }),
        output: "yes",
      });
    }
  }
  return out;
}

const READ_ARROW_1000 = Array.from(
  { length: 1000 },
  (_, i) => `${String(i + 1).padStart(6, " ")}→export function step_${i}(x: number): number { return x + ${i}; }`,
).join("\n");

const READ_TAB_1000 = Array.from(
  { length: 1000 },
  (_, i) => `${String(i + 1).padStart(6, " ")}\tconst item_${i} = computeValue(state, ${i});`,
).join("\n");

const SEARCH_RG_1000 = Array.from(
  { length: 1000 },
  (_, i) =>
    `/Users/cmux/work/cmux/webviews/src/agent-session/acpmux/conversation/mod_${i % 40}.ts:${(i % 250) + 1}:  const result_${i} = evaluateToken(row, index);`,
).join("\n");

const SEARCH_HEADING_1000 = Array.from({ length: 50 }, (_, f) => {
  const header = `/Users/cmux/work/cmux/webviews/src/pages/area_${f}/file_${f}.ts`;
  const lines = Array.from(
    { length: 19 },
    (_, l) => `${l * 5 + 1}${l % 4 === 0 ? "-" : ":"}  const line_${f}_${l} = transform(input);`,
  );
  return `${header}\n${lines.join("\n")}`;
}).join("\n\n");

function buildFileCardFixtures(count: number): Array<{ tool: Tool; text: string; cwd: string }> {
  const out: Array<{ tool: Tool; text: string; cwd: string }> = [];
  for (let i = 0; i < count; i += 1) {
    if (i % 2 === 0) {
      out.push({
        tool: {
          id: `fc-${i}`,
          title: "Read",
          kind: "read",
          status: "completed",
          inputSummary: JSON.stringify({ file_path: `/repo/src/file_${i}.ts`, offset: 1, limit: 200 }),
        },
        text: i % 4 === 0 ? READ_ARROW_1000 : READ_TAB_1000,
        cwd: "/repo",
      });
    } else {
      out.push({
        tool: {
          id: `fc-${i}`,
          title: "Grep",
          kind: "search",
          status: "completed",
          inputSummary: JSON.stringify({ pattern: `evaluateToken_${i}`, path: "/repo/webviews/src" }),
        },
        text: i % 4 === 1 ? SEARCH_RG_1000 : SEARCH_HEADING_1000,
        cwd: "/repo",
      });
    }
  }
  return out;
}

function buildTurnActivities(count: number): Activity[] {
  const nonForum = buildNonForumCommands(count);
  const forumTools = buildMatchingForumTools(20);
  const forumMcp = buildForumMcpTools(20);
  const subsession = buildSubsessionTools(20);
  const agents = buildAgentTools(20);
  const items: Activity[] = [];
  for (let i = 0; i < count; i += 1) {
    const m = i % 10;
    if (m < 4) {
      items.push({
        kind: "tool",
        text: "Run",
        tool: {
          id: `tg-${i}`,
          title: "Run",
          kind: "execute",
          status: "completed",
          command: nonForum[i]!,
          output: `ok ${i}\n`,
          exitCode: 0,
          startedAt: i * 100,
          endedAt: i * 100 + 40,
        },
      });
    } else if (m === 4) {
      const t = forumTools[i % forumTools.length]!;
      items.push({ kind: "tool", text: t.title, tool: { ...t, id: `tg-${i}` } });
    } else if (m === 5) {
      const t = forumMcp[i % forumMcp.length]!.tool;
      items.push({ kind: "tool", text: t.title, tool: { ...t, id: `tg-${i}` } });
    } else if (m === 6) {
      const t = subsession[i % subsession.length]!.tool;
      items.push({ kind: "tool", text: t.title, tool: { ...t, id: `tg-${i}` } });
    } else if (m === 7) {
      const t = agents[i % agents.length]!;
      items.push({ kind: "tool", text: t.title, tool: { ...t, id: `tg-${i}` } });
    } else if (m === 8) {
      items.push({
        kind: "tool",
        text: "Read",
        tool: {
          id: `tg-${i}`,
          title: `Read src/mod_${i}.ts`,
          kind: "read",
          status: "completed",
          locations: [`/repo/src/mod_${i}.ts`],
        },
      });
    } else {
      items.push({ kind: "thought", text: `Thinking about step ${i}...` });
    }
  }
  return items;
}

// ---- Timing harness ----

const quantile = (sorted: readonly number[], q: number) =>
  sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))]!;

function bench(name: string, rounds: number, fn: (round: number) => number) {
  for (let w = 0; w < 3; w += 1) fn(w);
  const samples: number[] = [];
  let sink = 0;
  for (let r = 0; r < rounds; r += 1) {
    const t0 = performance.now();
    sink += fn(r + 3);
    samples.push(performance.now() - t0);
  }
  if (sink < 0) throw new Error("unreachable");
  samples.sort((a, b) => a - b);
  const p50 = quantile(samples, 0.5);
  const p95 = quantile(samples, 0.95);
  console.log(`${name.padEnd(32)} p50=${p50.toFixed(4)} ms  p95=${p95.toFixed(4)} ms  n=${rounds}`);
  return { name, p50, p95 };
}

const nonForumCmds = buildNonForumCommands(200);
const matchingForumColdBatches = Array.from({ length: 18 }, () => buildMatchingForumTools(80));
const matchingForumWarm = buildMatchingForumTools(80);
const forumMcpColdBatches = Array.from({ length: 28 }, () => buildForumMcpTools(200));
const forumMcpWarm = buildForumMcpTools(200);
const subsessionColdBatches = Array.from({ length: 28 }, () => buildSubsessionTools(160));
const subsessionWarm = buildSubsessionTools(160);
const agentColdBatches = Array.from({ length: 18 }, () => buildAgentTools(160));
const agentWarm = buildAgentTools(160);
const fileCardWarm = buildFileCardFixtures(40);
const turnColdBatches = Array.from({ length: 18 }, () => buildTurnActivities(200));
const turnWarm = buildTurnActivities(200);

const results = [
  bench("forum_shell.non_forum.200", 25, () => {
    let hits = 0;
    for (let i = 0; i < nonForumCmds.length; i += 1) {
      if (forumShellMod.forumCommand(nonForumCmds[i]!) !== undefined) hits += 1;
    }
    return hits;
  }),
  bench("forum_shell.matching.cold", 15, (r) => {
    const tools = matchingForumColdBatches[r]!;
    let hits = 0;
    for (let i = 0; i < tools.length; i += 1) {
      if (forumShellMod.forumShellCall(tools[i]!) !== undefined) hits += 1;
    }
    return hits;
  }),
  bench("forum_shell.matching.warm", 25, () => {
    let hits = 0;
    for (let i = 0; i < matchingForumWarm.length; i += 1) {
      if (forumShellMod.forumShellCall(matchingForumWarm[i]!) !== undefined) hits += 1;
    }
    return hits;
  }),
  bench("forum_mcp.mixed.cold", 25, (r) => {
    const items = forumMcpColdBatches[r]!;
    let hits = 0;
    for (let i = 0; i < items.length; i += 1) {
      if (forumCallsMod.forumCall(items[i]!.tool, items[i]!.named) !== undefined) hits += 1;
    }
    return hits;
  }),
  bench("forum_mcp.mixed.warm", 25, () => {
    let hits = 0;
    for (let i = 0; i < forumMcpWarm.length; i += 1) {
      if (forumCallsMod.forumCall(forumMcpWarm[i]!.tool, forumMcpWarm[i]!.named) !== undefined) hits += 1;
    }
    return hits;
  }),
  bench("subsession_call.mixed.cold", 25, (r) => {
    const items = subsessionColdBatches[r]!;
    let hits = 0;
    for (let i = 0; i < items.length; i += 1) {
      if (subsessionMod.subsessionCall(items[i]!.tool, items[i]!.named) !== undefined) hits += 1;
    }
    return hits;
  }),
  bench("subsession_call.mixed.warm", 25, () => {
    let hits = 0;
    for (let i = 0; i < subsessionWarm.length; i += 1) {
      if (subsessionMod.subsessionCall(subsessionWarm[i]!.tool, subsessionWarm[i]!.named) !== undefined) hits += 1;
    }
    return hits;
  }),
  bench("agent_call.mixed.cold", 15, (r) => {
    const tools = agentColdBatches[r]!;
    let hits = 0;
    for (let i = 0; i < tools.length; i += 1) {
      if (agentCallsMod.agentCall(tools[i]!) !== undefined) hits += 1;
    }
    return hits;
  }),
  bench("agent_call.mixed.warm", 25, () => {
    let hits = 0;
    for (let i = 0; i < agentWarm.length; i += 1) {
      if (agentCallsMod.agentCall(agentWarm[i]!) !== undefined) hits += 1;
    }
    return hits;
  }),
  bench("file_results.read_1000", 25, () => {
    const a = fileResultsMod.readPeek("/repo/src/a.ts", READ_ARROW_1000, 1, true);
    const b = fileResultsMod.readPeek("/repo/src/b.ts", READ_TAB_1000, 1, true);
    return (a?.end ?? 0) + (b?.end ?? 0);
  }),
  bench("file_results.search_1000", 25, () => {
    const a = fileResultsMod.searchResult(SEARCH_RG_1000, "/repo", false);
    const b = fileResultsMod.searchResult(SEARCH_HEADING_1000, "/repo", false);
    return (a?.matches ?? 0) + (b?.matches ?? 0);
  }),
  bench("file_card.warm.40", 15, () => {
    let hits = 0;
    for (let i = 0; i < fileCardWarm.length; i += 1) {
      const f = fileCardWarm[i]!;
      if (fileResultsMod.fileCard(f.tool, f.text, f.cwd) !== undefined) hits += 1;
    }
    return hits;
  }),
  bench("tool_groups.turn_200.cold", 15, (r) => {
    return toolGroupsMod.toolGroups(turnColdBatches[r]!, "card").length;
  }),
  bench("tool_groups.turn_200.warm", 25, () => {
    return toolGroupsMod.toolGroups(turnWarm, "card").length;
  }),
];

console.log(`JSON_SUMMARY ${JSON.stringify(results)}`);
