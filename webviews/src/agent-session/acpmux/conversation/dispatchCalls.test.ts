// l10n-allow-file: test fixtures.
import { expect, test } from "bun:test";
import type { AcpmuxActivity } from "../../../chat/transcript/model";
import { translate } from "../../../chat/transcript/i18n";
import { dispatchCall } from "../../../chat/transcript/conversation/dispatchCalls";
import { briefAnchor, lineLabel } from "../../../chat/transcript/conversation/dispatchCardModel";
import { toolGroups } from "../../../chat/transcript/conversation/toolGroups";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

const activity = (title: string, input: unknown, output?: unknown, status = "completed"): AcpmuxActivity => {
  const tool: Tool = {
    id: title,
    title,
    status,
    inputSummary: JSON.stringify(input),
    ...(output === undefined ? {} : { output: typeof output === "string" ? output : JSON.stringify(output) }),
  };
  return { kind: "tool", text: title, tool };
};

test("parses a non-Claude/Codex ACP dispatch event from the shared metadata envelope", () => {
  const item = activity(
    "acp.dispatch",
    {
      title: "Diff viewer on the right",
      brief: "Move the diff viewer right.",
      target: "cx3-s14-header",
      host: "cmux16",
    },
    {
      event: {
        kind: "dispatch",
        briefId: "b-17",
        title: "Diff viewer on the right",
        from: "opus",
        to: "cx3-s14-header",
        host: "cmux16",
        status: "running",
      },
    },
  );
  expect(dispatchCall(item)).toMatchObject({
    kind: "dispatch",
    briefId: "b-17",
    title: "Diff viewer on the right",
    from: "opus",
    to: "cx3-s14-header",
    host: "cmux16",
    status: "running",
  });
  expect(toolGroups([item])[0]?.type).toBe("dispatch");
  expect(
    dispatchCall(
      activity(
        "mcp__relay__call",
        { prompt: "ordinary" },
        { event: { kind: "report", briefId: "b-17", summary: "Done" } },
      ),
    ),
  ).toMatchObject({ kind: "report", briefId: "b-17" });
});

test("parses Codex MCP envelopes for dispatch and reports", () => {
  expect(
    dispatchCall(
      activity("codex_apps.dispatch call", {
        server: "codex_apps",
        tool: "dispatch",
        arguments: { title: "Qwen task", brief: "Inspect it." },
      }),
    ),
  ).toMatchObject({ kind: "dispatch", title: "Qwen task", text: "Inspect it." });
  expect(
    dispatchCall(
      activity("codex_apps.report call", {
        server: "codex_apps",
        tool: "report",
        arguments: { brief_id: "b-17", summary: "Done" },
      }),
    ),
  ).toMatchObject({ kind: "report", briefId: "b-17", summary: "Done" });
});

test("parses canonical cmux MCP names and nested brief identities", () => {
  const item = activity(
    "mcp__cmux__agent_dispatch",
    { title: "T", body: "B", target: "cmux16", stop_condition: "pass" },
    {
      brief: {
        id: "brf_1",
        from: { actor_id: "opus", session_id: "src", harness: "opencode", host: "cosmic-gray" },
        to: { host: "cmux16", session_id: "dst", harness: "pi" },
        status: "running",
      },
    },
  );
  expect(dispatchCall(item)).toMatchObject({
    kind: "dispatch",
    briefId: "brf_1",
    from: "opus",
    to: "cmux16",
    host: "cmux16",
    sessionId: "dst",
  });
  expect(dispatchCall(activity("cmux.agent_steer", { brief_id: "brf_1", text: "Keep going" }))).toMatchObject({
    kind: "steer",
    briefId: "brf_1",
  });
});

test("parses descriptor names in a generic Codex MCP envelope", () => {
  expect(
    dispatchCall(
      activity("MCP call", {
        server: "cmux",
        tool: "agent_dispatch",
        arguments: { title: "T", body: "B" },
      }),
    ),
  ).toMatchObject({ kind: "dispatch", title: "T", text: "B" });
});

test("does not classify unrelated MCP or shell envelopes by tool word alone", () => {
  expect(
    dispatchCall(activity("github.report", { server: "github", tool: "report", arguments: { issue: 4 } })),
  ).toBeUndefined();
  expect(dispatchCall(activity("Shell", { tool: "report", command: "echo report" }))).toBeUndefined();
});

test("recognizes steer, report and briefs aliases without classifying ordinary shell work", () => {
  expect(
    dispatchCall(activity("mcp__acpmux__steer", { brief_id: "b-17", text: "Keep the title short." })),
  ).toMatchObject({
    kind: "steer",
    briefId: "b-17",
  });
  expect(dispatchCall(activity("cmux.report", { briefId: "b-17", summary: "Done", status: "reported" }))).toMatchObject(
    {
      kind: "report",
      briefId: "b-17",
      summary: "Done",
    },
  );
  expect(dispatchCall(activity("acpmux.briefs_ls", {}, { briefs: [{ id: "b-17" }, { id: "b-18" }] }))).toMatchObject({
    kind: "briefs",
    count: 2,
  });
  const shell = activity("Shell", { command: "bun run dispatch" });
  expect(dispatchCall(shell)).toBeUndefined();
  expect(toolGroups([shell])[0]?.type).toBe("item");
  for (const title of ["mcp__github__report_issue", "mcp__slack__steer_message", "mcp__foo__dispatch_file"]) {
    expect(dispatchCall(activity(title, { title: "ordinary MCP call" }))).toBeUndefined();
  }
  expect(dispatchCall(activity("mcp__relay__call", { result: { kind: "report" } }))).toBeUndefined();
  expect(dispatchCall(activity("dispatch", { title: "A brief" }))).toMatchObject({ kind: "dispatch" });
  expect(dispatchCall(activity("Shell", { command: "echo acpmux dispatch" }))).toBeUndefined();
  const cli = activity("Shell", { command: "acpmux dispatch brief.md --host cmux16" });
  cli.tool!.command = "acpmux dispatch brief.md --host cmux16";
  expect(dispatchCall(cli)).toMatchObject({ kind: "dispatch" });
  expect(toolGroups([cli])[0]?.type).toBe("dispatch");
});

test("dispatch cards use the compact copy and link wording", () => {
  const call = {
    kind: "dispatch" as const,
    briefId: "b-17",
    title: "Diff viewer on the right",
    to: "cx3-s14-header",
    host: "cmux16",
  };
  expect(lineLabel(translate, call, "'Diff viewer on the right'", "cx3-s14-header · cmux16")).toBe(
    "Sent to 'Diff viewer on the right' → cx3-s14-header · cmux16",
  );
  expect(briefAnchor("b:17")).toBe("brief-b-17");
});

test("dispatch lifecycle words in report prose are not acknowledgements", () => {
  for (const output of ["Not merged yet.", "Previously reported a failure.", "The session was never steered."]) {
    expect(dispatchCall(activity("cmux.report", { brief_id: "b-17" }, output))?.status).toBe("completed");
  }
});

test("a requested report status is not a confirmed lifecycle transition", () => {
  expect(dispatchCall(activity("cmux.report", { brief_id: "b-17", status: "merged" }))?.status).toBe("completed");
  expect(
    dispatchCall(activity("cmux.report", { brief_id: "b-17", status: "reported" }, undefined, "in_progress"))?.status,
  ).toBe("running");
});

test("dispatch status comes from the structured acknowledgement", () => {
  expect(
    dispatchCall(activity("cmux.report", { status: "merged" }, { brief: { id: "b-17", status: "reported" } }))?.status,
  ).toBe("reported");
  expect(dispatchCall(activity("cmux.report", {}, { event: { kind: "report", status: "merged" } }))?.status).toBe(
    "merged",
  );
});

test("failed dispatch calls cannot show a successful requested or returned status", () => {
  expect(dispatchCall(activity("cmux.report", { status: "reported" }, undefined, "failed"))?.status).toBe("failed");
  const rejected = activity("acpmux report", {}, { status: "merged" });
  rejected.tool!.exitCode = 1;
  expect(dispatchCall(rejected)?.status).toBe("failed");
});

test("each call is read once: a pass over a long history parses no call again, and no plain output", () => {
  const parse = JSON.parse;
  let parsed = 0;
  JSON.parse = ((text: string, reviver?: Parameters<typeof JSON.parse>[1]) => {
    parsed += 1;
    return parse(text, reviver);
  }) as typeof JSON.parse;
  try {
    const read = activity("Read", { path: "src/a.ts" }, "export const a = 1;\n");
    const dispatch = activity("dispatch", { title: "A brief" });
    expect(dispatchCall(read)).toBeUndefined();
    const first = dispatchCall(dispatch);
    // The read's input is JSON; its output, a file's text, is never parsed.
    const once = parsed;
    expect(once).toBe(2);
    for (let pass = 0; pass < 3; pass += 1) {
      expect(dispatchCall(read)).toBeUndefined();
      expect(dispatchCall(dispatch)).toBe(first);
      // A shaped copy of the item keeps its tool: still read once.
      expect(dispatchCall({ ...dispatch })).toBe(first);
    }
    expect(parsed).toBe(once);
  } finally {
    JSON.parse = parse;
  }
});
