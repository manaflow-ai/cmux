// l10n-allow-file: test fixtures and the English the rows draw, not shipped UI.
// iPhone Use calls (`ip_*`, `ip.*` in cmux_exec) render as Computer Use calls do: one line saying what
// the agent did on the phone, the phone glyph, the screenshot at the row's edge, failures in the row.
import { afterEach, expect, test } from "bun:test";
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxActivity } from "../model";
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

const shot = "data:image/png;base64,iVBORw0KGgo=";
const phoneIcon = (container: HTMLElement) => container.querySelector('.cv-tool__icon [data-icon="device.phone"]');

test("a tap on an element the result names reads its label, in both tenses, with the phone glyph", async () => {
  const running = await render(<McpCallRow item={mcpItem("ip-1", "mcp__cmux__ip_tap", { element: "e12" })} />);
  expect(running.textContent).toBe("Tapping on iPhone");
  expect(phoneIcon(running)).not.toBeNull();
  await act(async () => root!.unmount());
  root = undefined;
  const output = JSON.stringify({ ok: true, element: { id: "e12", label: "Settings" } });
  const done = await render(<McpCallRow item={mcpItem("ip-2", "mcp__cmux__ip_tap", { element: "e12" }, output)} />);
  expect(done.textContent).toBe("Tapped “Settings” on iPhone");
  expect(phoneIcon(done)).not.toBeNull();
});

test("a tap at a point says where", async () => {
  const container = await render(
    <McpCallRow item={mcpItem("ip-3", "mcp__cmux__ip_tap", { phone: "sim:ABC", x: 120.4, y: 340 }, '{"ok":true}')} />,
  );
  expect(container.textContent).toBe("Tapped on iPhone at 120, 340");
  const item = mcpItem("ip-3b", "mcp__cmux__ip_tap", { x: 120, y: 340 });
  expect(toolLabel(item.tool!, item.text, (cmd) => cmd)).toBe("Tapping on iPhone at 120, 340");
});

test("typing, keys, buttons, links and apps read as what they did", async () => {
  const cases: [string, Record<string, unknown>, string][] = [
    ["mcp__cmux__ip_type_text", { text: "hello" }, "Typed “hello” on iPhone"],
    ["mcp__cmux__ip_press_key", { key: "return" }, "Pressed Return on iPhone"],
    ["mcp__cmux__ip_press_key", { key: "a", modifiers: ["command"] }, "Pressed ⌘A on iPhone"],
    ["mcp__cmux__ip_press_button", { button: "home" }, "Pressed Home on iPhone"],
    ["mcp__cmux__ip_screenshot", { phone: "dev:00008160" }, "Took a screenshot of iPhone"],
    ["mcp__cmux__ip_get_ui_tree", {}, "Read the iPhone screen"],
    ["mcp__cmux__ip_open_url", { url: "https://example.com/docs/" }, "Opened example.com/docs on iPhone"],
    ["mcp__cmux__ip_launch_app", { bundle_id: "com.apple.Preferences" }, "Opened com.apple.Preferences on iPhone"],
    ["mcp__cmux__ip_swipe", { from_x: 1, from_y: 2, to_x: 3, to_y: 4 }, "Swiped on iPhone"],
    ["mcp__cmux__ip_long_press", { element: "Notes" }, "Long-pressed “Notes” on iPhone"],
    ["mcp__cmux__ip_double_tap", { x: 5, y: 6 }, "Double-tapped on iPhone at 5, 6"],
  ];
  for (const [title, input, expected] of cases) {
    const item = mcpItem(`ip-${title}`, title, input, '{"ok":true}');
    expect(toolLabel(item.tool!, item.text, (cmd) => cmd)).toBe(expected);
  }
  const container = await render(
    <McpCallRow item={mcpItem("ip-4", "mcp__cmux__ip_type_text", { text: "hello" }, '{"ok":true}')} />,
  );
  expect(container.textContent).toBe("Typed “hello” on iPhone");
});

test("a screenshot shows its image at the row's edge, from the result's envelope", async () => {
  const output = JSON.stringify({
    content: [
      { type: "text", text: '{"ok":true}' },
      { type: "image", mimeType: "image/png", data: "iVBORw0KGgo=" },
    ],
  });
  const container = await render(<McpCallRow item={mcpItem("ip-5", "mcp__cmux__ip_screenshot", {}, output)} />);
  expect(container.querySelector(".cv-tool__text")?.textContent).toBe("Took a screenshot of iPhone");
  const img = container.querySelector(".cv-tool-visual img") as HTMLImageElement | null;
  expect(img?.getAttribute("src")).toStartWith("data:image/png");
});

test("an acting call's observe screenshot shows too", async () => {
  const item = mcpItem("ip-6", "mcp__cmux__ip_tap", { x: 10, y: 20 }, '{"ok":true}');
  item.tool!.images = [shot];
  const container = await render(<McpCallRow item={item} />);
  expect(container.querySelector(".cv-tool__text")?.textContent).toBe("Tapped on iPhone at 10, 20");
  expect((container.querySelector(".cv-tool-visual img") as HTMLImageElement | null)?.getAttribute("src")).toBe(shot);
});

test("a failed call keeps its title and says it failed in the row", async () => {
  const item = mcpItem("ip-7", "mcp__cmux__ip_tap", { element: "Settings" }, '{"error":"No phone is booted"}');
  item.tool!.status = "failed";
  const container = await render(<McpCallRow item={item} />);
  expect(container.querySelector(".cv-tool__text")?.textContent).toStartWith("Tapped “Settings” on iPhone");
  expect(container.querySelector(".cv-tool__failed")).not.toBeNull();
  expect(phoneIcon(container)).not.toBeNull();
});

test("cmux_exec calling ip.* reads as iPhone Use while running and from its call log when done", async () => {
  const script = 'await ip.screenshot({}); await ip.tap({ x: 1, y: 2 }); await ip.type_text({ text: "hi" });';
  const running = await render(<McpCallRow item={mcpItem("ip-8", "mcp__cmux__cmux_exec", { script })} />);
  expect(running.textContent).toBe("Tapping on iPhone and 2 more steps");
  expect(phoneIcon(running)).not.toBeNull();
  await act(async () => root!.unmount());
  root = undefined;
  const output = JSON.stringify({
    calls: 2,
    call_log: [
      { name: "ip_get_ui_tree", ok: true },
      { name: "ip_type_text", ok: true },
    ],
    logs: [],
    result: { ok: true },
  });
  const done = await render(<McpCallRow item={mcpItem("ip-9", "mcp__cmux__cmux_exec", { script }, output)} />);
  expect(done.textContent).toBe("Typed on iPhone and 1 more step");
});

test("an ip variable's own methods in a script are not iPhone Use", async () => {
  const script = 'const ip = "10.0.0.1"; return ip.split(".");';
  const container = await render(<McpCallRow item={mcpItem("ip-10", "mcp__cmux__cmux_exec", { script })} />);
  expect(phoneIcon(container)).toBeNull();
  expect(container.textContent).not.toContain("iPhone");
});

test("grouped calls read once with their count and the phone glyph", async () => {
  const a = mcpItem("ip-11", "mcp__cmux__ip_press_key", { key: "delete" }, '{"ok":true}');
  const b = mcpItem("ip-12", "mcp__cmux__ip_press_key", { key: "delete" }, '{"ok":true}');
  const container = await render(<McpCallRows items={[a, b]} disclosureKey="ip-group" />);
  expect(container.textContent).toBe("Pressed Delete on iPhone ×2");
  expect(phoneIcon(container)).not.toBeNull();
});

test("a batch headlines its first acting step", async () => {
  const item = mcpItem(
    "ip-13",
    "mcp__cmux__ip_batch",
    { steps: [{ action: "screenshot" }, { action: "tap", element: "General" }, { action: "wait" }] },
    '{"ok":true}',
  );
  expect(toolLabel(item.tool!, item.text, (cmd) => cmd)).toBe("Tapped “General” on iPhone and 2 more steps");
});

test("another server's ip_ tool is not iPhone Use", async () => {
  const container = await render(
    <McpCallRow item={mcpItem("ip-14", "mcp__netinfo__ip_lookup", { host: "example.com" }, '{"ok":true}')} />,
  );
  expect(phoneIcon(container)).toBeNull();
  expect(container.textContent).not.toContain("iPhone");
});
