// l10n-allow-file: public-safe child transcript fixtures, not shipped copy.
import { expect, test } from "bun:test";
import { SubagentFold } from "../../../chat/transcript/subagents/subagentFold";
import { isCompletedPlumbingTool } from "../../../chat/transcript/hiddenTools";

type Step = { update: Record<string, unknown>; acpmux: Record<string, unknown> };
const own = (update: Record<string, unknown>, id = "parent"): Step => ({
  update,
  acpmux: { subagent: id },
});
const spawn = (id: string, parent: string | null): Step => ({
  update: { sessionUpdate: "subagent_spawned" },
  acpmux: { subagents: [{ id, parent, name: `Sample ${id}` }] },
});
const text = (kind: string, value: string) => own({ sessionUpdate: kind, content: { type: "text", text: value } });
const tool = (id: string, extra: Record<string, unknown> = {}) =>
  own({
    sessionUpdate: "tool_call",
    toolCallId: id,
    title: id,
    kind: "execute",
    rawInput: { command: `echo ${id}` },
    ...extra,
  });
const feed = (fold: SubagentFold, step: Step, at: number) =>
  fold.reduce(
    {
      seq: at,
      at: at * 1_000,
      msg: { params: { update: step.update, _meta: { acpmux: step.acpmux } } },
    },
    step.update,
  );

test("child views preserve call generations, match cold replay and keep old snapshots immutable", () => {
  const steps: Step[] = [
    spawn("parent", null),
    text("agent_message_chunk", "Read the samples."),
    text("agent_thought_chunk", "Inspect "),
    text("agent_thought_chunk", "every item."),
    // A real ToolSearch runs no command: one that did would be work (hiddenTools.ts).
    tool("hidden", {
      title: "ToolSearch",
      kind: "other",
      rawInput: { query: "select:Read" },
      _meta: { claude: { tool: "ToolSearch" } },
    }),
    own({ sessionUpdate: "tool_call_update", toolCallId: "hidden", status: "completed" }),
    tool("first", { status: "completed" }),
    tool("second", { status: "in_progress" }),
    text("agent_message_chunk", "First pass finished."),
    spawn("nested", "parent"),
    own({ sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Nested sample." } }, "nested"),
    own({
      sessionUpdate: "tool_call_update",
      toolCallId: "second",
      status: "completed",
      content: { type: "text", text: "done" },
    }),
    spawn("another", "parent"),
    {
      update: { sessionUpdate: "subagent_state_update" },
      acpmux: { subagents: [{ id: "nested", state: "completed" }] },
    },
    text("agent_message_chunk", "Next pass."),
    text("agent_thought_chunk", "Read another file."),
    tool("read", { kind: "read", locations: [{ path: "sample.ts" }], status: "completed" }),
    text("agent_message_chunk", "Begin another check."),
    own({
      sessionUpdate: "tool_call_update",
      toolCallId: "first",
      content: { type: "text", text: "late first" },
    }),
    tool("first", { rawInput: { command: "echo reused" }, status: "in_progress" }),
  ];
  const fold = new SubagentFold();
  let published = fold.views();
  let frozen = JSON.stringify(published);
  for (const [at, step] of steps.entries()) {
    feed(fold, step, at + 1);
    if (at % 4 === 1 || at % 4 === 2) continue;
    const next = fold.views();
    const replay = new SubagentFold();
    steps.slice(0, at + 1).forEach((entry, index) => feed(replay, entry, index + 1));
    expect(next).toEqual(replay.views());
    expect(JSON.stringify(published)).toBe(frozen);
    published = next;
    frozen = JSON.stringify(next);
  }
  const before = fold.views().parent!;
  const activity = before.find((row) => row.kind === "activity")!;
  expect(
    before
      .flatMap((row) => row.items ?? [])
      .filter((item) => item.tool?.id === "first")
      .map((item) => [item.tool?.command, item.tool?.output]),
  ).toEqual([
    ["echo first", "late first"],
    ["echo reused", undefined],
  ]);
  expect(
    activity.items?.filter((item) => item.tool?.id === "hidden").every((item) => isCompletedPlumbingTool(item.tool)),
  ).toBe(true);
  expect(activity.items?.find((item) => item.tool?.id === "second")?.tool?.output).toBe("done");
  feed(
    fold,
    {
      update: { sessionUpdate: "subagent_state_update" },
      acpmux: { subagents: [{ id: "another", state: "failed" }] },
    },
    steps.length + 1,
  );
  const after = fold.views().parent!;
  expect(after).not.toBe(before);
  expect(after.find((row) => row.id === activity.id)).toBe(activity);
  expect(JSON.stringify(published)).toBe(frozen);
  expect(after.find((row) => row.kind === "subagents")?.subagents?.map((agent) => agent.state)).toEqual([
    "completed",
    "failed",
  ]);
  expect(fold.views().parent).toBe(after);
});

test("a subagent's background shell that ended reads ended in its view, never running", async () => {
  const { transcriptBackground } = await import("../../../chat/transcript/summary/sessionSummary");
  const fold = new SubagentFold();
  const steps: Step[] = [
    spawn("parent", null),
    tool("watch", {
      status: "in_progress",
      rawInput: { command: "bun run dev", run_in_background: true },
    }),
    own({
      sessionUpdate: "background_task_update",
      toolCallId: "watch",
      state: "running",
      taskId: "b1",
    }),
    own({
      sessionUpdate: "tool_call_update",
      toolCallId: "watch",
      status: "completed",
      content: { type: "text", text: "Command running in background with ID: b1" },
    }),
  ];
  steps.forEach((step, index) => feed(fold, step, index + 1));
  const running = (rows: Parameters<typeof transcriptBackground>[0]) =>
    transcriptBackground(rows)
      .tasks.filter((task) => task.state === "running")
      .map((task) => task.id);
  expect(running(fold.views().parent!)).toEqual(["watch"]);
  // Stopped at its background time limit, as Claude Code reports it to the subagent's session.
  feed(
    fold,
    own({
      sessionUpdate: "background_task_update",
      toolCallId: "watch",
      state: "stopped",
      taskId: "b1",
      summary: "Background command was stopped after reaching its background time limit",
    }),
    steps.length + 1,
  );
  const view = fold.views().parent!;
  expect(running(view)).toEqual([]);
  const call = view.flatMap((row) => row.items ?? []).find((item) => item.tool?.id === "watch")?.tool;
  expect(call?.background?.state).toBe("stopped");
  // A late running update leaves it ended.
  feed(fold, own({ sessionUpdate: "background_task_update", toolCallId: "watch", state: "running" }), steps.length + 2);
  expect(running(fold.views().parent!)).toEqual([]);
});
