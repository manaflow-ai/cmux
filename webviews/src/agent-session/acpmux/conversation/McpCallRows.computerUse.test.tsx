// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxActivity } from "../model";
import { COMPUTER_USE_TILE } from "../toolMentionTiles";
import { toolLabel } from "../toolPaths";
import { McpCallRow, McpCallRows } from "./McpCallRows";
import { resetTranscriptDisclosure } from "./transcriptDisclosureModel";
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

test("cmux_exec calling cu.click renders the Computer Use tile icon and label", async () => {
  const item = mcpItem("cu-1", "mcp__cmux__cmux_exec", { script: 'await cu.click({ window_id: "Chrome" });' });
  const container = await render(<McpCallRow item={item} />);
  const img = container.querySelector(".cv-tool__icon img") as HTMLImageElement | null;
  expect(img?.getAttribute("src")).toBe(COMPUTER_USE_TILE);
  expect(container.textContent).toBe("Using Computer Use: click Chrome");
  expect(toolLabel(item.tool!, item.text, (cmd) => cmd)).toBe("Using Computer Use: click Chrome");
});

test("cmux_exec with finished cu_get_ui_tree call_log renders Used Computer Use label", async () => {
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
  expect(container.textContent).toBe("Used Computer Use: get UI tree");
});

test("multi-step Computer Use script highlights acting step and counts other steps", async () => {
  const output = JSON.stringify({
    calls: 3,
    call_log: [
      { name: "cu_get_ui_tree", ok: true },
      { name: "cu_click", ok: true },
      { name: "cu_type_text", ok: true },
    ],
    logs: [],
    result: { ok: true },
  });
  const container = await render(
    <McpCallRow
      item={mcpItem(
        "cu-multi",
        "mcp__cmux__cmux_exec",
        { script: 'await cu.get_ui_tree({ window_id: "Notes" }); await cu.click({}); await cu.type_text({});' },
        output,
      )}
    />,
  );
  expect(container.textContent).toBe("Used Computer Use: click Notes and 2 more steps");
});

test("truncated Computer Use call_log still headlines the acting step", async () => {
  const output = JSON.stringify({
    calls: 5,
    call_log_truncated: true,
    call_log: [
      { name: "cu_get_ui_tree", ok: true },
      { name: "cu_click", ok: true },
    ],
    logs: [],
    result: { ok: true },
  });
  const container = await render(
    <McpCallRow
      item={mcpItem(
        "cu-trunc",
        "mcp__cmux__cmux_exec",
        { script: 'await cu.get_ui_tree({ window_id: "Safari" });' },
        output,
      )}
    />,
  );
  expect(container.textContent).toBe("Used Computer Use: click Safari and 4 more steps");
});

test("direct cmux-computer-use MCP tool call renders Using Computer Use label", async () => {
  const running = await render(
    <McpCallRow item={mcpItem("cu-3", "mcp__cmux-computer-use__screenshot", { window_id: "Chrome" })} />,
  );
  const img = running.querySelector(".cv-tool__icon img") as HTMLImageElement | null;
  expect(img?.getAttribute("src")).toBe(COMPUTER_USE_TILE);
  expect(running.textContent).toBe("Using Computer Use: screenshot Chrome");
});

test("direct cmux-computer-use MCP tool call omits numeric window_id", async () => {
  const finishedNumeric = await render(
    <McpCallRow item={mcpItem("cu-4", "mcp__cmux-computer-use__get_ui_tree", { window_id: "12345" }, '{"ok":true}')} />,
  );
  expect(finishedNumeric.textContent).toBe("Used Computer Use: get UI tree");
});

test("direct cmux-computer-use MCP tool call omits ws_ opaque window_id", async () => {
  const finishedWorkspaceId = await render(
    <McpCallRow item={mcpItem("cu-4b", "mcp__cmux-computer-use__click", { window_id: "ws_4f2a" }, '{"ok":true}')} />,
  );
  expect(finishedWorkspaceId.textContent).toBe("Used Computer Use: click");
});

test("direct cmux cu_* tools and grouped Computer Use calls render Computer Use labels", async () => {
  const c1 = mcpItem("cu-5", "mcp__cmux__cu_click", { window_id: "Calculator" }, '{"ok":true}');
  const c2 = mcpItem("cu-6", "mcp__cmux__cu_click", { window_id: "Calculator" }, '{"ok":true}');
  const container = await render(<McpCallRows items={[c1, c2]} disclosureKey="cu-group" />);
  const img = container.querySelector(".cv-tool__icon img") as HTMLImageElement | null;
  expect(img?.getAttribute("src")).toBe(COMPUTER_USE_TILE);
  expect(container.textContent).toBe("Used Computer Use: click Calculator ×2");
});

test("non-Computer-Use cmux_exec script does not render the Computer Use tile icon or label", async () => {
  const container = await render(
    <McpCallRow item={mcpItem("ws-1", "mcp__cmux__cmux_exec", { script: "return await cmux.workspace_list();" })} />,
  );
  expect(container.querySelector(".cv-tool__icon img")).toBeNull();
  expect(container.textContent).not.toContain("Computer Use");
});

test("cu.* inside comments or string literals is ignored", async () => {
  const script = `// cu.click({ window_id: "Chrome" })\nconst note = "cu.screenshot()";\nreturn await cmux.workspace_list();`;
  const container = await render(<McpCallRow item={mcpItem("ws-2", "mcp__cmux__cmux_exec", { script })} />);
  expect(container.querySelector(".cv-tool__icon img")).toBeNull();
  expect(container.textContent).not.toContain("Computer Use");
});

test("Antigravity Run mcp_cmux_cmux_exec calls parse and render Computer Use icon and label", async () => {
  const item = mcpItem("agy-cu-1", "Run mcp_cmux_cmux_exec", {
    script: 'await cu.click({ window_id: "Calculator" });',
    toolSummary: "Click calculator",
  });
  const container = await render(<McpCallRow item={item} />);
  const img = container.querySelector(".cv-tool__icon img") as HTMLImageElement | null;
  expect(img?.getAttribute("src")).toBe(COMPUTER_USE_TILE);
  expect(container.textContent).toBe("Using Computer Use: click Calculator");
  expect(toolLabel(item.tool!, item.text, (cmd) => cmd)).toBe("Using Computer Use: click Calculator");
});

test("Antigravity Run mcp_cmux_cmux_exec docs call renders cmux search title", async () => {
  const output = JSON.stringify({ calls: 0, call_log: [], logs: [], result: { tools: [] } });
  const container = await render(
    <McpCallRow
      item={mcpItem("agy-docs-1", "Run mcp_cmux_cmux_exec", { script: 'return await cmux.docs("cu");' }, output)}
    />,
  );
  expect(container.querySelector(".cv-tool__icon img")).toBeNull();
  expect(container.textContent).toBe("Searched cmux tools for cu");
});
