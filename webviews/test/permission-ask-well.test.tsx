// The ask card's well (Unified C2, Lucas 2026-11-29 lab outputs/2026-11-29-permission-menus): what the
// ask runs scrolls inside the well at once, the edge with more past it fades, and the header offers
// Expand only while the well holds more than it shows. Expand opens the well to 300 px and Collapse
// closes it. A command that fits draws no Expand and no fade.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { settleReact } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const globals = globalThis as Record<string, unknown>;
const globalKeys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Node",
  "MutationObserver",
  "ResizeObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = globalKeys.map((key) => [key, key in globals, globals[key]] as const);
Object.assign(globals, {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  ResizeObserver: class {
    constructor(_callback: () => void) {}
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0) as unknown as number,
  cancelAnimationFrame: (handle: number) => clearTimeout(handle),
  IS_REACT_ACT_ENVIRONMENT: true,
});
const domClasses = Object.getOwnPropertyNames(dom.window).filter(
  (key) => /^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in globals),
);
for (const key of domClasses) globals[key] = (dom.window as unknown as Record<string, unknown>)[key];

// jsdom lays nothing out: the well's scroller reports the content's height and the well's own height
// (136 px for a command, 300 px once expanded), as the card's CSS draws them.
let contentHeight = 0;
const isScroller = (element: Element) => element.classList.contains("acpmux-ask-well-scroll");
const proto = dom.window.HTMLElement.prototype;
const savedScroll = Object.getOwnPropertyDescriptor(dom.window.Element.prototype, "scrollHeight");
const savedClient = Object.getOwnPropertyDescriptor(dom.window.Element.prototype, "clientHeight");
Object.defineProperty(proto, "scrollHeight", {
  configurable: true,
  get(this: HTMLElement) {
    return isScroller(this) ? contentHeight : 0;
  },
});
Object.defineProperty(proto, "clientHeight", {
  configurable: true,
  get(this: HTMLElement) {
    if (!isScroller(this)) return 0;
    const box = this.closest(".acpmux-ask-well")?.hasAttribute("data-expanded") ? 300 : 136;
    return Math.min(box, contentHeight);
  },
});

afterAll(async () => {
  await settleReact();
  delete (proto as unknown as Record<string, unknown>).scrollHeight;
  delete (proto as unknown as Record<string, unknown>).clientHeight;
  if (savedScroll) Object.defineProperty(dom.window.Element.prototype, "scrollHeight", savedScroll);
  if (savedClient) Object.defineProperty(dom.window.Element.prototype, "clientHeight", savedClient);
  for (const [key, had, value] of saved) {
    if (had) globals[key] = value;
    else delete globals[key];
  }
  for (const key of domClasses) if (!saved.some(([savedKey]) => savedKey === key)) delete globals[key];
  dom.window.close();
});

const { act, useState } = await import("react");
const { createRoot } = await import("react-dom/client");
const { AskCode, AskExpand, AskWell } = await import("../src/agent-session/acpmux/permissions/AskCard");

/// The well and its header button wired as PermissionCard.tsx wires them.
function Ask({ code }: { code: string }) {
  const [expanded, setExpanded] = useState(false);
  const [overflow, setOverflow] = useState(false);
  return (
    <div className="acpmux-permission-ask">
      <AskExpand
        expanded={expanded}
        overflow={overflow}
        controls="well-code"
        onToggle={() => setExpanded((open) => !open)}
      />
      <AskWell kind="code" expanded={expanded} onOverflow={setOverflow} id="well-code">
        <AskCode>{code}</AskCode>
      </AskWell>
    </div>
  );
}

async function mount(height: number) {
  contentHeight = height;
  const host = dom.window.document.createElement("div");
  dom.window.document.body.append(host);
  const root = createRoot(host);
  await act(async () => root.render(<Ask code={"echo line\n".repeat(Math.max(1, Math.round(height / 18)))} />));
  return {
    host,
    expand: () => host.querySelector<HTMLButtonElement>(".acpmux-ask-expand"),
    well: () => host.querySelector(".acpmux-ask-well")!,
    scroller: () => host.querySelector<HTMLElement>(".acpmux-ask-well-scroll")!,
    unmount: async () => {
      await act(async () => root.unmount());
      host.remove();
    },
  };
}

test("a command taller than the well offers Expand, fades at the bottom, and opens to 300 px", async () => {
  const ask = await mount(720);
  expect(ask.well().getAttribute("data-kind")).toBe("code");
  expect(ask.well().hasAttribute("data-expanded")).toBe(false);
  expect(ask.scroller().getAttribute("data-fade")).toBe("bottom");
  // The whole command is in the well, never cut.
  expect(ask.host.querySelector(".acpmux-ask-code code")?.textContent).toBe("echo line\n".repeat(40));

  const expand = ask.expand();
  expect(expand?.textContent).toBe("Expand");
  expect(expand?.getAttribute("aria-expanded")).toBe("false");
  expect(expand?.getAttribute("aria-controls")).toBe("well-code");

  await act(async () => expand!.click());
  expect(ask.well().hasAttribute("data-expanded")).toBe(true);
  expect(ask.expand()?.textContent).toBe("Collapse");
  expect(ask.expand()?.getAttribute("aria-expanded")).toBe("true");
  // Still taller than 300 px: the bottom still fades.
  expect(ask.scroller().getAttribute("data-fade")).toBe("bottom");

  await act(async () => ask.expand()!.click());
  expect(ask.well().hasAttribute("data-expanded")).toBe(false);
  expect(ask.expand()?.textContent).toBe("Expand");
  await ask.unmount();
});

test("the fade follows the scroll: both edges in the middle, the top at the end", async () => {
  const ask = await mount(720);
  const scroller = ask.scroller();
  let top = 0;
  Object.defineProperty(scroller, "scrollTop", { configurable: true, get: () => top });

  const flushFrame = () => new Promise<void>((resolve) => setTimeout(resolve, 0));
  top = 200;
  await act(async () => {
    scroller.dispatchEvent(new dom.window.Event("scroll"));
    await flushFrame();
  });
  expect(scroller.getAttribute("data-fade")).toBe("both");

  top = 720 - 136;
  await act(async () => {
    scroller.dispatchEvent(new dom.window.Event("scroll"));
    await flushFrame();
  });
  expect(scroller.getAttribute("data-fade")).toBe("top");
  await ask.unmount();
});

test("a command that fits draws no Expand and no fade", async () => {
  const ask = await mount(54);
  expect(ask.expand()).toBeNull();
  expect(ask.scroller().hasAttribute("data-fade")).toBe(false);
  expect(ask.well().hasAttribute("data-expanded")).toBe(false);
  await ask.unmount();
});
