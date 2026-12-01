// l10n-allow-file: test fixture arguments, not shipped UI.
// An agent's tool result renders an extension's chat widget (cmux.chat.widget/1) under the call: the
// page asks the daemon which extension answers (`cmux.apps.panels.route`), mounts that answer on the
// chatWidget surface and draws its scene with the sections' renderer. No answer draws nothing.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxActivity } from "../../../chat/transcript/model";
import { MockAppPanelsClient } from "../../../apps/scene/panelsMock";
import { setExperimentSwitches } from "../../../experiments/switches";
import { ChatWidgetClientContext, widgetTool } from "../../../chat/transcript/conversation/toolWidgetModel";
import { ChatWidgetMount } from "../../../apps/scene/chatWidgetClient";
import { ToolRow } from "../../../chat/transcript/conversation/ToolRow";
import { resetTranscriptDisclosure } from "../../../chat/transcript/conversation/transcriptDisclosureModel";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const GLOBALS = [
  "window",
  "document",
  "navigator",
  "Node",
  "NodeFilter",
  "HTMLElement",
  "Element",
  "IS_REACT_ACT_ENVIRONMENT",
];

// Settings > Advanced > Experiments > Extension Chat Widgets; each test but the off one turns it on.
beforeEach(() => setExperimentSwitches({ chatWidgets: true }));

afterEach(async () => {
  setExperimentSwitches({});
  if (root) await act(async () => root!.unmount());
  resetTranscriptDisclosure();
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

async function render(node: ReactNode): Promise<HTMLElement> {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of GLOBALS) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    NodeFilter: dom.window.NodeFilter,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const container = dom.window.document.getElementById("root")!;
  await act(async () => {
    root = createRoot(container);
    root.render(node);
  });
  return container;
}

/** Lets the route, mount and scene subscription answer, and React commit what they drew. */
async function settle() {
  for (let i = 0; i < 6; i++) await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
}

function call(title: string, status: string, input: unknown, id = "toolu_42"): AcpmuxActivity {
  return {
    kind: "tool",
    text: title,
    tool: { id, title, kind: "other", status, inputSummary: JSON.stringify(input), output: '{"title":"x"}' },
  };
}

const PR_CALL = call("mcp__github__get_pull_request", "completed", {
  owner: "manaflow-ai",
  repo: "cmux",
  pullNumber: 42,
});

test("an MCP call is routed by its mcp__<server>__<tool> name with its arguments", () => {
  expect(widgetTool(PR_CALL.tool!)).toEqual({
    name: "mcp__github__get_pull_request",
    title: "mcp__github__get_pull_request",
    status: "completed",
    input: { owner: "manaflow-ai", repo: "cmux", pullNumber: 42 },
    output: '{"title":"x"}',
  });
});

test("an agent's tool result renders the extension's widget under the call", async () => {
  const client = new MockAppPanelsClient();
  const container = await render(
    <ChatWidgetClientContext.Provider value={client}>
      <ToolRow item={PR_CALL} />
    </ChatWidgetClientContext.Provider>,
  );
  await settle();
  expect(client.routes).toEqual([{ key: "tool:toolu_42", tool: widgetTool(PR_CALL.tool!) }]);
  const widget = container.querySelector(".cv-tool-widget");
  expect(widget?.getAttribute("data-app")).toBe("local/pr-card");
  const rows = [...widget!.querySelectorAll('[data-app-type="Row"]')].map((row) => row.textContent ?? "");
  expect(rows[0]).toContain("manaflow-ai/cmux #42");
  expect(rows.some((row) => row.includes("test (macos)"))).toBe(true);
});

test("a call no extension answers, or one still running, draws no widget and mounts nothing", async () => {
  const client = new MockAppPanelsClient();
  const container = await render(
    <ChatWidgetClientContext.Provider value={client}>
      <ToolRow item={call("mcp__linear__get_issue", "completed", { id: "ENG-1" }, "toolu_50")} />
      <ToolRow item={{ ...PR_CALL, tool: { ...PR_CALL.tool!, id: "toolu_43", status: "in_progress" } }} />
    </ChatWidgetClientContext.Provider>,
  );
  await settle();
  expect(container.querySelector(".cv-tool-widget")).toBeNull();
  // The running call is not asked about until it ends; the other is asked once and gets no widget.
  expect(client.routes.map((route) => (route as { key: string }).key)).toEqual(["tool:toolu_50"]);
});

test("without a page host (an older host or a plain browser) a call looks as it always did", async () => {
  const container = await render(
    <ChatWidgetClientContext.Provider value={null}>
      <ToolRow item={PR_CALL} />
    </ChatWidgetClientContext.Provider>,
  );
  await settle();
  expect(container.querySelector(".cv-tool-widget")).toBeNull();
});

test("with Extension Chat Widgets off (the default) a finished call is not routed and draws no card", async () => {
  setExperimentSwitches({});
  const client = new MockAppPanelsClient();
  const container = await render(
    <ChatWidgetClientContext.Provider value={client}>
      <ToolRow item={PR_CALL} />
    </ChatWidgetClientContext.Provider>,
  );
  await settle();
  expect(client.routes).toEqual([]);
  expect(container.querySelector(".cv-tool-widget")).toBeNull();
  expect(container.querySelector(".cv-tool__text")).not.toBeNull();

  // Turned on, the same call is routed once and its card draws; turned off again, the card goes.
  await act(async () => setExperimentSwitches({ chatWidgets: true }));
  await settle();
  expect(client.routes.length).toBe(1);
  expect(container.querySelector(".cv-tool-widget")).not.toBeNull();
  await act(async () => setExperimentSwitches({}));
  await settle();
  expect(container.querySelector(".cv-tool-widget")).toBeNull();
  expect(client.routes.length).toBe(1);
});

test("a stop and a new start while the route is pending leave one mount, not two", async () => {
  const client = new MockAppPanelsClient();
  const ops: string[] = [];
  const call = client.call.bind(client);
  client.call = ((op: string, input: unknown) => {
    ops.push(op);
    return call(op, input);
  }) as typeof client.call;
  const owner = new ChatWidgetMount(client, { key: "tool:toolu_42", tool: widgetTool(PR_CALL.tool!) });
  owner.start();
  owner.stop();
  owner.start();
  for (let i = 0; i < 6; i++) await new Promise((resolve) => setTimeout(resolve, 0));
  expect(ops.filter((op) => op === "cmux.apps.panels.route").length).toBe(2);
  expect(ops.filter((op) => op === "cmux.apps.panels.mount").length).toBe(1);
  expect(owner.getSnapshot()?.panel.app).toBe("local/pr-card");
  owner.stop();
  expect(owner.getSnapshot()).toBeUndefined();
});
