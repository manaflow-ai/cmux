import { describe, expect, test } from "bun:test";
import type { Translate } from "../../i18n";
import type { WorkflowSummary } from "../../summary/workflow";
import { NativeInfoActions } from "./model";
import { tasksSection, type TasksSectionInput } from "./tasks";

const t = ((key: string) => key) as Translate;

const workflow = (over: Partial<WorkflowSummary>): WorkflowSummary => ({
  id: "call_1",
  title: "One helper per open Antigravity PR: fix CI, merge",
  state: "running",
  phases: [],
  agents: [],
  startedAt: 1_000,
  ...over,
});

function rows(workflows: WorkflowSummary[], finishedOpen = true) {
  const input: TasksSectionInput = {
    open: true,
    processes: [],
    transcriptTasks: [],
    listed: true,
    scheduled: [],
    workflows,
    local: true,
    now: 17_000,
    finishedOpen,
    onFinishedOpen: () => {},
  };
  return tasksSection(input, new NativeInfoActions(), t)?.rows ?? [];
}

describe("Session Info's native Background tasks: workflows", () => {
  test("a running workflow is one row with its counts and time, then its phase and agents", () => {
    const drawn = rows([
      workflow({
        phases: [{ id: "0", name: "Land PRs", state: "running", agentIds: ["a", "b"] }],
        agents: [
          { id: "a", name: "Land #86407", state: "running", agentId: "a7b0b963" },
          { id: "b", name: "Land #86419", state: "completed", agentId: "42d6d751" },
        ],
      }),
    ]);
    expect(drawn.map((row) => row.id)).toEqual([
      "workflow:call_1",
      "phase:call_1/0",
      "workflowAgent:call_1/a",
      "workflowAgent:call_1/b",
    ]);
    expect(drawn[0]?.title).toBe("One helper per open Antigravity PR: fix CI, merge");
    expect(drawn[0]?.trailing).toBe("16s");
  });

  test("a description the title already says is not repeated", () => {
    const same = rows([workflow({ description: "One helper per open Antigravity PR: fix CI, merge" })]);
    expect(same.map((row) => row.id)).toEqual(["workflow:call_1"]);
    expect(same[0]?.subtitle).toBeUndefined();
    const more = rows([workflow({ title: "land_prs", description: "Fix CI, merge" })]);
    expect(more[0]?.subtitle).toBe("Fix CI, merge");
  });

  test("a finished workflow is one row in the finished fold, its error on one line", () => {
    const failed = workflow({
      id: "call_2",
      title: "Fan out one helper per open Antigravity PR",
      description: "Fan out one helper per open Antigravity PR",
      state: "failed",
      elapsedMs: 4_000,
      error: "workflow execution failed (line 22): TypeError: parallel()\nTraceback ...",
    });
    const drawn = rows([workflow({}), failed]);
    expect(drawn.map((row) => row.id)).toEqual(["workflow:call_1", "finished", "workflow:call_2"]);
    expect(drawn[1]?.title).toBe("rail.finished");
    expect(drawn[2]?.subtitle).toBe("workflow execution failed (line 22): TypeError: parallel()");
    expect(drawn[2]?.tone).toBe("failed");
    expect(rows([workflow({}), failed], false).map((row) => row.id)).toEqual(["workflow:call_1", "finished"]);
  });
});
