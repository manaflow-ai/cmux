import { Glob } from "bun";
import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import postcss from "postcss";
import { factorSharedCss, scanTopLevelEndOffsets } from "../scripts/pages/factor-shared-css.mjs";
import { BtwNotes, type BtwNote } from "../src/agent-session/acpmux/aside/btwNotes";
import { isCompletedPlumbingTool } from "../src/agent-session/acpmux/hiddenTools";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { ChildRowView, childRows, type ChildEntry } from "../src/agent-session/acpmux/subagents/childRows";
import type { Subagent } from "../src/agent-session/acpmux/subagents/subagentFold";
import { attributeCommands } from "../src/agent-session/acpmux/summary/workflowView";
import { visibleTasks, type Intent, type Mirror } from "../src/pages/tasks/model";

type BackgroundCommand = Parameters<typeof attributeCommands>[0][number];
type WorkflowSummary = Parameters<typeof attributeCommands>[1][number];
type WorkflowAgent = WorkflowSummary["agents"][number];
type Task = ReturnType<typeof visibleTasks>[number];

const webviewsDir = path.resolve(import.meta.dir, "..");

function makePrng(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    return state / 0x100000000;
  };
}

describe("perf-wave34: factorSharedCss & scanTopLevelEndOffsets", () => {
  test("scanTopLevelEndOffsets matches postcss.parse(css).nodes on every webviews/src/**/*.css file", () => {
    let checked = 0;
    for (const file of new Glob("src/**/*.css").scanSync({ cwd: webviewsDir })) {
      const css = readFileSync(path.join(webviewsDir, file), "utf8");
      const expected = new Set<number>();
      for (const node of postcss.parse(css).nodes) {
        const end = node.source?.end?.offset;
        if (typeof end === "number") expected.add(end);
      }
      const got = scanTopLevelEndOffsets(css);
      expect(got).not.toBeNull();
      expect([...got!].sort((a, b) => a - b)).toEqual([...expected].sort((a, b) => a - b));
      checked += 1;
    }
    expect(checked).toBeGreaterThan(50);
  });

  test("handles comments before vs inside selectors, Tailwind v4 escapes, url() comments, and EOF fallback", () => {
    const cases: Array<{ styles: string[]; expectedShared: string }> = [
      {
        // Comment inside selector must NOT split at `*/`
        styles: [".shared{color:red}.sel /* c */ .a{color:blue}", ".shared{color:red}.sel /* c */ .b{color:green}"],
        expectedShared: ".shared{color:red}",
      },
      {
        // Standalone top-level comment IS a valid PostCSS boundary
        styles: [".shared{color:red}/* top */.a{color:blue}", ".shared{color:red}/* top */.b{color:green}"],
        expectedShared: ".shared{color:red}/* top */",
      },
      {
        // Tailwind v4 top-level backslash escapes and url() comments
        styles: [
          '.foo\\{bar\\}{background:url("data:image/png;base64,AA" /* ) }{ */)}.one{color:red}',
          '.foo\\{bar\\}{background:url("data:image/png;base64,AA" /* ) }{ */)}.two{color:blue}',
        ],
        expectedShared: '.foo\\{bar\\}{background:url("data:image/png;base64,AA" /* ) }{ */)}',
      },
      {
        // Semicolon-less @import at EOF falls back to PostCSS cleanly
        styles: ['@charset "utf-8";.a{color:red}@import "x"', '@charset "utf-8";.a{color:red}@import "x"'],
        expectedShared: '@charset "utf-8";.a{color:red}@import "x"',
      },
    ];
    for (const { styles, expectedShared } of cases) {
      const { shared, remainders } = factorSharedCss(styles);
      expect(shared).toBe(expectedShared);
      expect(remainders.map((tail) => shared + tail)).toEqual(styles);
    }

    expect(scanTopLevelEndOffsets(".a{color:red /* unclosed")).toBeNull();
    expect(scanTopLevelEndOffsets(".a{color:red")).toBeNull();
    expect(scanTopLevelEndOffsets('.a{background:url("x.png"')).toBeNull();
    expect(scanTopLevelEndOffsets("@media (min-width:1px{}")).toBeNull();
    expect(scanTopLevelEndOffsets('@import "x"')).toBeNull();
  });
});

describe("perf-wave34: ChildRowView copy-on-write & O(1) tool indexing", () => {
  test("incremental streaming matches batch replay and keeps prior published snapshots deeply immutable", () => {
    const entries: ChildEntry[] = [];
    let seq = 1;
    const push = (entry: Omit<ChildEntry, "event"> & { at?: number }) => {
      const at = entry.at ?? 1000 + seq * 10;
      const { at: _at, ...rest } = entry;
      entries.push({ event: { seq: seq++, at } as ChildEntry["event"], ...rest });
    };

    push({ update: { sessionUpdate: "user_message_chunk", content: { type: "text", text: "Go" } } });
    push({ update: { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "Plan " } } });
    push({ update: { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "step 1" } } });
    // Plumbing tool starts -> completes (toolCount goes 1 -> 0)
    push({
      update: {
        sessionUpdate: "tool_call",
        toolCallId: "plumb-1",
        title: "ToolSearch",
        kind: "other",
        status: "in_progress",
        _meta: { claude: { tool: "ToolSearch" } },
      },
    });
    push({
      update: {
        sessionUpdate: "tool_call_update",
        toolCallId: "plumb-1",
        status: "completed",
        rawOutput: { ok: true },
      },
    });
    // Regular tools with multiple updates + interleaved thoughts + background task update
    for (let i = 0; i < 8; i += 1) {
      const id = `call-${i}`;
      push({
        update: {
          sessionUpdate: "tool_call",
          toolCallId: id,
          title: `Run ${i}`,
          kind: "execute",
          status: "in_progress",
        },
      });
      push({
        update: {
          sessionUpdate: "tool_call_update",
          toolCallId: id,
          status: "in_progress",
          rawOutput: { stdout: "a\n" },
        },
      });
      if (i === 2) {
        push({ update: { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "mid-thought " } } });
        push({ update: { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "continued" } } });
      }
      push({
        update: {
          sessionUpdate: "tool_call_update",
          toolCallId: id,
          status: "completed",
          rawOutput: { stdout: "a\nb\n" },
        },
      });
    }
    push({
      update: {
        sessionUpdate: "background_task_update",
        toolCallId: "call-1",
        state: "completed",
        exitCode: 0,
      },
    });
    // Late running update after ended must be ignored
    push({
      update: {
        sessionUpdate: "background_task_update",
        toolCallId: "call-1",
        state: "running",
      },
    });
    // Assistant message split across two messageIds
    push({
      update: { sessionUpdate: "agent_message_chunk", messageId: "m1", content: { type: "text", text: "Hello " } },
    });
    push({
      update: { sessionUpdate: "agent_message_chunk", messageId: "m1", content: { type: "text", text: "world" } },
    });
    push({
      update: { sessionUpdate: "agent_message_chunk", messageId: "m2", content: { type: "text", text: "Second" } },
    });
    push({ spawned: "child-2" });
    push({ update: { sessionUpdate: "omitted" } });
    push({ update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Final" } } });

    const agents = new Map<string, Subagent>([
      ["sub-1", { id: "sub-1", state: "running" } as Subagent],
      ["child-2", { id: "child-2", state: "done" } as Subagent],
    ]);

    const incremental = new ChildRowView("sub-1");
    const savedSnapshots: Array<{ snap: AcpmuxRow[]; json: string }> = [];
    for (let i = 1; i <= entries.length; i += 1) {
      const snap = incremental.update(entries.slice(0, i), agents, entries.length);
      // Verify incremental toolCount matches full filter on every activity row
      for (const row of snap) {
        if (row.kind === "activity" && row.items) {
          const expectedCount = row.items.filter(
            (item) => item.kind === "tool" && !isCompletedPlumbingTool(item.tool),
          ).length;
          expect(row.toolCount).toBe(expectedCount);
        }
      }
      if (i % 5 === 0) savedSnapshots.push({ snap, json: JSON.stringify(snap) });
    }
    const finalIncremental = incremental.update(entries, agents, entries.length);
    const finalBatch = childRows("sub-1", entries, agents, entries.length);
    expect(finalIncremental).toEqual(finalBatch);

    // Every earlier published snapshot must be completely unmutated
    for (const { snap, json } of savedSnapshots) {
      expect(JSON.stringify(snap)).toBe(json);
    }
  });
});

describe("perf-wave34: attributeCommands differential parity", () => {
  function referenceAttributeCommands(commands: readonly BackgroundCommand[], workflows: readonly WorkflowSummary[]) {
    const byAgent = new Map<string, BackgroundCommand[]>();
    const byWorkflow = new Map<string, BackgroundCommand[]>();
    const own: BackgroundCommand[] = [];
    const add = (map: Map<string, BackgroundCommand[]>, key: string, command: BackgroundCommand) =>
      map.set(key, [...(map.get(key) ?? []), command]);
    for (const command of commands) {
      const workflow = workflows.find(
        (each) =>
          (command.subagent !== undefined && each.id === command.subagent) ||
          (command.workflowAgent !== undefined &&
            (command.subagent === undefined || command.subagent === each.id) &&
            each.agents.some((agent) => agent.agentId === command.workflowAgent)),
      );
      if (!workflow) {
        own.push(command);
        continue;
      }
      const agent =
        command.workflowAgent !== undefined
          ? workflow.agents.find((each) => each.agentId === command.workflowAgent)
          : undefined;
      if (agent) add(byAgent, agent.id, command);
      else add(byWorkflow, workflow.id, command);
    }
    return { own, workflows: { byAgent, byWorkflow } };
  }

  test("matches reference across 200 randomized cases including duplicate workflow and agent IDs", () => {
    const rand = makePrng(34001);
    for (let trial = 0; trial < 200; trial += 1) {
      const wfCount = Math.floor(rand() * 5);
      const workflows: WorkflowSummary[] = [];
      for (let w = 0; w < wfCount; w += 1) {
        const wfId = rand() < 0.15 ? "wf-0" : `wf-${w}`;
        const agentCount = Math.floor(rand() * 5);
        const agents: WorkflowAgent[] = [];
        for (let a = 0; a < agentCount; a += 1) {
          const agentId = rand() < 0.1 ? undefined : rand() < 0.2 ? "shared-agent" : `ag-${w}-${a}`;
          agents.push({
            id: `wf${w}-a${a}`,
            agentId,
            name: `A${a}`,
            state: "running",
          } as WorkflowAgent);
        }
        workflows.push({ id: wfId, title: `W${w}`, state: "running", agents } as WorkflowSummary);
      }
      const cmdCount = Math.floor(rand() * 25);
      const commands: BackgroundCommand[] = [];
      for (let c = 0; c < cmdCount; c += 1) {
        const subRoll = rand();
        const subagent =
          subRoll < 0.35 ? undefined : subRoll < 0.8 ? `wf-${Math.floor(rand() * Math.max(1, wfCount))}` : "wf-missing";
        const agRoll = rand();
        const workflowAgent =
          agRoll < 0.25
            ? undefined
            : agRoll < 0.45
              ? "shared-agent"
              : agRoll < 0.85
                ? `ag-${Math.floor(rand() * Math.max(1, wfCount))}-${Math.floor(rand() * 4)}`
                : "ag-missing";
        commands.push({ id: `cmd-${c}`, subagent, workflowAgent } as BackgroundCommand);
      }
      const got = attributeCommands(commands, workflows);
      const expected = referenceAttributeCommands(commands, workflows);
      expect(got.own).toEqual(expected.own);
      expect([...got.workflows.byAgent.entries()]).toEqual([...expected.workflows.byAgent.entries()]);
      expect([...got.workflows.byWorkflow.entries()]).toEqual([...expected.workflows.byWorkflow.entries()]);
    }
  });
});

describe("perf-wave34: BtwNotes.rows differential parity", () => {
  function referenceBtwRows(rows: AcpmuxRow[], notes: readonly BtwNote[]): AcpmuxRow[] {
    const result = [...rows];
    for (const note of notes) {
      const row: AcpmuxRow = {
        id: note.id,
        kind: "btw",
        at: note.at,
        version: note.answer !== undefined || note.error !== undefined ? 2 : 1,
        text: note.answer,
      };
      const anchor = result.findIndex((entry) => entry.id === note.anchorId);
      let at = anchor < 0 ? result.findIndex((entry) => entry.at > note.at) : anchor + 1;
      if (at < 0) at = result.length;
      while (at < result.length && result[at]!.kind === "btw" && result[at]!.at <= note.at) at += 1;
      result.splice(at, 0, row);
    }
    return result;
  }

  test("matches sequential insertion across 300 randomized cases including out-of-order, equal timestamps, and fallbacks", () => {
    const rand = makePrng(34002);
    const store = new BtwNotes();
    for (let trial = 0; trial < 300; trial += 1) {
      const rowCount = Math.floor(rand() * 15);
      const monotonic = rand() < 0.75;
      const includePreBtw = rand() < 0.1;
      let t = 100;
      const baseRows: AcpmuxRow[] = [];
      for (let i = 0; i < rowCount; i += 1) {
        if (monotonic) t += Math.floor(rand() * 20);
        else t = Math.floor(rand() * 300);
        baseRows.push({
          id: rand() < 0.1 ? "dup-row" : `r-${i}`,
          kind: includePreBtw && i === 2 ? "btw" : i % 2 === 0 ? "user" : "assistant",
          at: t,
          version: 1,
        });
      }
      const noteCount = 1 + Math.floor(rand() * 10);
      const notes: BtwNote[] = [];
      for (let n = 0; n < noteCount; n += 1) {
        const anchorRoll = rand();
        let anchorId: string;
        if (anchorRoll < 0.1 && n > 0) anchorId = `btw-${n - 1}`;
        else if (anchorRoll < 0.55 && rowCount > 0) anchorId = baseRows[Math.floor(rand() * rowCount)]!.id;
        else anchorId = `missing-${n}`;
        notes.push({
          id: `btw-${n}`,
          sessionId: "s1",
          anchorId,
          at: Math.floor(rand() * 320),
          question: `q${n}`,
          answer: n % 2 === 0 ? `a${n}` : undefined,
        });
      }
      const got = store.rows(baseRows, "s1", notes);
      const expected = referenceBtwRows(baseRows, notes);
      expect(got.map((r) => r.id)).toEqual(expected.map((r) => r.id));
    }
  });
});

describe("perf-wave34: visibleTasks move ordering differential parity", () => {
  function referenceVisibleTasks(mirror: Mirror, pending: readonly Intent[]): string[] {
    const tasks = new Map(mirror.tasks);
    const moves: Array<{ task: string; after?: string | null; before?: string | null }> = [];
    for (const { kind, unsent } of pending) {
      if (unsent) continue;
      if (kind.type === "move") moves.push(kind);
    }
    let order = [...tasks.values()]
      .filter((task) => !task.archived && !task.deleted)
      .sort((a, b) => a.sort_key.localeCompare(b.sort_key) || a.number - b.number);
    for (const move of moves) {
      const moving = order.find((task) => task.id === move.task);
      if (!moving) continue;
      order = order.filter((task) => task.id !== move.task);
      const after = move.after ? order.findIndex((task) => task.id === move.after) : -1;
      const before = move.before ? order.findIndex((task) => task.id === move.before) : -1;
      const at = after >= 0 ? after + 1 : before >= 0 ? before : order.length;
      order.splice(at, 0, moving);
    }
    return order.map((task) => task.id);
  }

  test("matches reference across 200 randomized move sequences including self-target, missing targets, head/tail, and chains", () => {
    const rand = makePrng(34003);
    for (let trial = 0; trial < 200; trial += 1) {
      const n = Math.floor(rand() * 25);
      const taskMap = new Map<string, Task>();
      for (let i = 0; i < n; i += 1) {
        const id = `t-${i}`;
        taskMap.set(id, {
          id,
          number: i + 1,
          title: `Task ${i}`,
          status: "todo",
          sort_key: String(i).padStart(4, "0"),
          updated_at: 1000 + i,
          archived: rand() < 0.1,
          deleted: rand() < 0.05,
          assignee: null,
          delegate: null,
        } as Task);
      }
      const mirror = {
        tasks: taskMap,
        statuses: [{ id: "todo", name: "To Do", category: "backlog" }],
        settings: { next_number: n + 1, default_status: "todo" },
        me: null,
      } as unknown as Mirror;

      const moveCount = Math.floor(rand() * 20);
      const pending: Intent[] = [];
      const pickId = () => (rand() < 0.15 || n === 0 ? "t-missing" : `t-${Math.floor(rand() * n)}`);
      for (let m = 0; m < moveCount; m += 1) {
        const task = pickId();
        const after = rand() < 0.45 ? pickId() : rand() < 0.1 ? task : null;
        const before = rand() < 0.45 ? pickId() : rand() < 0.1 ? task : null;
        pending.push({
          id: `mv-${m}`,
          kind: { type: "move", task, after, before },
          unsent: rand() < 0.1,
        } as unknown as Intent);
      }
      const got = visibleTasks(mirror, pending).map((t) => t.id);
      const expected = referenceVisibleTasks(mirror, pending);
      expect(got).toEqual(expected);
    }
  });
});
