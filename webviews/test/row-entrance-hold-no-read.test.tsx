// l10n-allow-file: the transcript fixture text is test data, not shipped UI.
// Leo 2026-11-30: "we should be able to get a smooth 120hz even when the app is under heavy load".
//
// An entering row's entrance is held for its first frame without reading the page: the mounting
// commit marks the row (data-entrance-hold, conversation.css pauses its animation) and the task
// after the next frame unmarks it. `getAnimations()` in that commit resolved the page's dirty style,
// about 8 ms at a streaming turn's end (bench/thread-rail-hover.bench.ts, ARMS=load).
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 10_000 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");

// Reads of a row's animations by its entrance (entranceClock.ts); offscreen motion's own reads,
// outside the commit, are not counted.
let reads = 0;
(dom.window.HTMLElement.prototype as unknown as { getAnimations: () => Animation[] }).getAnimations = () => {
  if (new Error().stack?.includes("entranceClock")) reads++;
  return [];
};
// Every time a row is marked (the record of an add has no old value).
const marked: string[] = [];
new dom.window.MutationObserver((records) => {
  for (const record of records)
    if (record.oldValue === null) marked.push((record.target as HTMLElement).dataset.rowId ?? "");
}).observe(dom.window.document, {
  subtree: true,
  attributes: true,
  attributeFilter: ["data-entrance-hold"],
  attributeOldValue: true,
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const row = (id: string, text: string): AcpmuxRow => ({
  id,
  kind: "user",
  text,
  version: 1,
  incoming: { kind: "notice", text },
  // Made when it arrives: a row from before the chat's open never enters (openBreakpoint.ts).
  at: Date.now(),
});

const waitForEntranceRelease = (node: HTMLElement) => {
  if (!node.hasAttribute("data-entrance-hold")) return Promise.resolve();
  return new Promise<void>((resolve) => {
    const observer = new dom.window.MutationObserver((records) => {
      if (
        records.some(
          (record) => record.target === node && record.attributeName === "data-entrance-hold" && record.oldValue === "",
        )
      ) {
        observer.disconnect();
        resolve();
      }
    });
    observer.observe(node, { attributes: true, attributeFilter: ["data-entrance-hold"], attributeOldValue: true });
    if (!node.hasAttribute("data-entrance-hold")) {
      observer.disconnect();
      resolve();
    }
  });
};

test("an entering row is marked for its first frame, not read, then unmarked", async () => {
  const Row = ({ row: item }: { row: AcpmuxRow }) => <div className="cv-tools">{item.text}</div>;
  const registry = { user: Row, assistant: Row } as never;
  const host = dom.window.document.createElement("div");
  dom.window.document.body.append(host);
  const root = createRoot(host);
  const render = (rows: AcpmuxRow[]) =>
    act(async () => {
      root.render(
        <VirtualTranscript
          rows={rows}
          registry={registry}
          sessionId="entrance-hold-session"
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
    });
  try {
    const existing = [row("notice-1", "Earlier notice")];
    await render(existing);
    reads = 0;
    marked.length = 0;
    await render([...existing, row("notice-2", "Background task finished")]);
    const node = host.querySelector<HTMLElement>('[data-row-id="notice-2"]');
    expect(node?.classList.contains("acpmux-row--enter")).toBe(true);
    expect({ marked, reads }).toEqual({ marked: ["notice-2"], reads: 0 });
    // The frame renders, then the posted task lets the entrance play.
    await waitForEntranceRelease(node!);
    expect(node!.hasAttribute("data-entrance-hold")).toBe(false);
    expect(reads).toBe(0);
  } finally {
    await act(async () => root.unmount());
    host.remove();
  }
});
