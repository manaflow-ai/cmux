// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxActivity } from "../../../chat/transcript/model";
import { COMPUTER_USE_TILE } from "../../../chat/transcript/toolMentions";
import { McpCallRow } from "../../../chat/transcript/conversation/McpCallRows";
import { resetTranscriptDisclosure } from "../../../chat/transcript/conversation/transcriptDisclosureModel";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"])
    if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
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
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(node);
  });
  return container;
}

const mcpItem = (id: string, title: string, input: Record<string, unknown>, output?: string): AcpmuxActivity => ({
  kind: "tool",
  text: title,
  tool: {
    id,
    title,
    kind: "other",
    status: output ? "completed" : "in_progress",
    inputSummary: JSON.stringify(input),
    ...(output ? { output } : {}),
  },
});

test("cmux_exec calling cu.click renders the Computer Use tile icon and step name", async () => {
  const container = await render(
    <McpCallRow item={mcpItem("cu-1", "mcp__cmux__cmux_exec", { script: 'await cu.click({ window_id: "Chrome" });' })} />,
  );
  const img = container.querySelector(".cv-tool__icon img") as HTMLImageElement | null;
  expect(img?.getAttribute("src")).toBe(COMPUTER_USE_TILE);
  expect(container.textContent).toContain("cu click");
});

test("cmux_exec with finished cu_get_ui_tree call_log renders the Computer Use tile icon", async () => {
  const output = JSON.stringify({
    calls: 1,
    call_log: [{ name: "cu_get_ui_tree", ok: true }],
    logs: [],
    result: { ok: true },
  });
  const container = await render(
    <McpCallRow item={mcpItem("cu-2", "mcp__cmux__cmux_exec", { script: "return await run();" }, output)} />,
  );
  const img = container.querySelector(".cv-tool__icon img") as HTMLImageElement | null;
  expect(img?.getAttribute("src")).toBe(COMPUTER_USE_TILE);
});

test("direct cmux-computer-use MCP tool call renders the Computer Use tile icon", async () => {
  const container = await render(
    <McpCallRow item={mcpItem("cu-3", "mcp__cmux-computer-use__screenshot", { window_id: "Chrome" })} />,
  );
  const img = container.querySelector(".cv-tool__icon img") as HTMLImageElement | null;
  expect(img?.getAttribute("src")).toBe(COMPUTER_USE_TILE);
});

test("non-Computer-Use cmux_exec script does not render the Computer Use tile icon", async () => {
  const container = await render(
    <McpCallRow item={mcpItem("ws-1", "mcp__cmux__cmux_exec", { script: "return await cmux.workspace_list();" })} />,
  );
  expect(container.querySelector(".cv-tool__icon img")).toBeNull();
});

test("cu.* inside comments or string literals is ignored", async () => {
  const script = `// cu.click({ window_id: "Chrome" })\nconst note = "cu.screenshot()";\nreturn await cmux.workspace_list();`;
  const container = await render(<McpCallRow item={mcpItem("ws-2", "mcp__cmux__cmux_exec", { script })} />);
  expect(container.querySelector(".cv-tool__icon img")).toBeNull();
  expect(container.textContent).not.toContain("cu click");
});
