// l10n-allow-file: regression test fixtures for Antigravity subagent transcript readback.
// Newer `agy acp` builds stream bare child `tool_call` updates onto the parent ACP connection
// (`subagents_antigravity.rs`, #86404), populating `subagentViews[id]` with tool rows only while
// omitting parent messages, thoughts, and assistant chatter. Once `agentId` is known, Antigravity
// subagent views must still pull `_acpmux/subagent_transcript` so parent messages and chatter show.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { BackgroundTasksPanel } from "./BackgroundTasksPanel";
import type { BackgroundGroup } from "./backgroundTasks";
import type { AcpmuxRow } from "../model";
import type { TranscriptRead } from "../summary/workflowTranscript";
import { shouldPullSubagentTranscript } from "../summary/useWorkflowTranscript";
import { settleReact } from "../../../../test/support/domTeardown";

const pane = globalThis as { __cmuxPaneStrings?: Record<string, Record<string, string>> };
pane.__cmuxPaneStrings ??= (await import("../generated/strings.json")).default;

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

afterEach(async () => {
  try {
    if (root) await act(async () => root!.unmount());
    root = undefined;
    await settleReact();
    dom?.window.close();
    dom = undefined;
  } finally {
    for (const [key, value] of saved) {
      if (value === undefined) delete scope[key];
      else scope[key] = value;
    }
    saved.clear();
  }
});

function mount(): { root: Root; container: HTMLElement } {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const keys = [
    "window",
    "document",
    "Node",
    "HTMLElement",
    "Element",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "ResizeObserver",
    "IS_REACT_ACT_ENVIRONMENT",
  ];
  for (const key of keys) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 1;
    },
    cancelAnimationFrame: () => {},
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
  return { root, container };
}

test("Antigravity subagent drill-in pulls transcript.jsonl even when streamed child tool calls populate views", async () => {
  const streamedToolRow: AcpmuxRow = {
    id: "call_1:activity-1",
    version: 1,
    at: 1000,
    kind: "activity",
    items: [
      {
        kind: "tool",
        text: "gh pr view 3786",
        status: "completed",
        tool: {
          id: "child-conv-1:cmd-1",
          title: "gh pr view 3786",
          kind: "execute",
          status: "completed",
        },
      },
    ],
  };

  const groups: BackgroundGroup[] = [
    {
      id: "agent:call_1",
      kind: "agent",
      name: "Independent PR Reviewer & Lander",
      state: "running",
      startedAt: 1000,
      running: [],
      finished: [],
      total: 1,
      failed: 0,
      agentId: "call_1",
      transcriptAgentId: "child-conv-1",
      subagent: {
        id: "call_1",
        agentId: "child-conv-1",
        parent: null,
        name: "Independent PR Reviewer & Lander",
        state: "running",
        background: true,
        startedAt: 1000,
      },
    },
  ];

  const requests: unknown[] = [];
  const readTranscript: TranscriptRead = async (params) => {
    requests.push(params);
    return {
      start: 0,
      end: 3,
      lines: 3,
      truncated: false,
      updates: [
        {
          sessionUpdate: "user_message_chunk",
          content: { type: "text", text: "Please cross-review PR #3786 from parent." },
        },
        {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Checking live CI status for #3786 now." },
        },
        {
          sessionUpdate: "tool_call",
          toolCallId: "step-2-0",
          name: "run_command",
          title: "gh pr view 3786",
          kind: "execute",
          status: "completed",
        },
      ],
    };
  };

  const { root: view, container } = mount();
  await act(async () => {
    view.render(
      <BackgroundTasksPanel
        groups={groups}
        views={{ call_1: [streamedToolRow] }}
        initialDrill={{ agentId: "call_1" }}
        ownLog={{
          chat: { session: "sess-1", harness: "antigravity" },
          read: async () => [],
          connected: true,
          readTranscript,
          connection: "conn-1",
        }}
        onClearFinished={() => {}}
      />,
    );
  });
  await act(async () => {
    await Promise.resolve();
  });

  expect(requests).toEqual([{ sessionId: "sess-1", agentId: "child-conv-1" }]);
  expect(container.textContent).toContain("Please cross-review PR #3786 from parent.");
  expect(container.textContent).toContain("Checking live CI status for #3786 now.");

  // Streaming another child tool call into `views` immediately triggers a transcript refresh.
  const secondStreamedToolRow: AcpmuxRow = {
    ...streamedToolRow,
    id: "call_1:activity-2",
    at: 2000,
  };
  await act(async () => {
    view.render(
      <BackgroundTasksPanel
        groups={groups}
        views={{ call_1: [streamedToolRow, secondStreamedToolRow] }}
        initialDrill={{ agentId: "call_1" }}
        ownLog={{
          chat: { session: "sess-1", harness: "antigravity" },
          read: async () => [],
          connected: true,
          readTranscript,
          connection: "conn-1",
        }}
        onClearFinished={() => {}}
      />,
    );
  });
  await act(async () => {
    await Promise.resolve();
  });
  expect(requests.length).toBe(2);
});

test("shouldPullSubagentTranscript keeps pulling Antigravity transcripts once agentId is known", () => {
  expect(
    shouldPullSubagentTranscript({
      paneId: "call_1",
      isWorkflowRequest: false,
      canPullTranscript: true,
      kind: "self",
      agentId: "child-conv-1",
    }),
  ).toBe(true);
  expect(
    shouldPullSubagentTranscript({
      paneId: "call_1",
      isWorkflowRequest: true,
      canPullTranscript: true,
      kind: "self",
      agentId: "child-conv-1",
    }),
  ).toBe(false);
  expect(
    shouldPullSubagentTranscript({
      paneId: "call_1",
      isWorkflowRequest: false,
      canPullTranscript: true,
      kind: "workflow",
      agentId: "child-conv-1",
    }),
  ).toBe(false);
  expect(
    shouldPullSubagentTranscript({
      paneId: "call_1",
      isWorkflowRequest: false,
      canPullTranscript: false,
      kind: "self",
      agentId: "child-conv-1",
    }),
  ).toBe(false);
  expect(
    shouldPullSubagentTranscript({
      paneId: "call_1",
      isWorkflowRequest: false,
      canPullTranscript: true,
      kind: "self",
      agentId: undefined,
    }),
  ).toBe(false);
});
