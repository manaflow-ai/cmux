// l10n-allow-file: test fixture rows, not shipped UI.
// TanStackTranscript keys React RowFrames by rowFrameKey(row) (`row.frame ?? row.id`) so a row
// whose id changes across an optimistic-send echo (`local-p2` -> `u-2` with `frame: "local-p2"`),
// a new-chat session adoption, or a keptKeys reload stays mounted without remounting. TanStack
// Virtual's itemSizeCache must use the same rowFrameKey so the measured DOM height is preserved
// instead of falling back to estimateSize and overlapping the rows below it.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { installTranscriptScrollHeight } = await importWithDom(() => import("./support/transcriptScrollHeight"));

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const rowHeights = new Map<string, number>();
const observers: { cb: ResizeObserverCallback; targets: Set<Element> }[] = [];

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
    private entry: { cb: ResizeObserverCallback; targets: Set<Element> };
    constructor(cb: ResizeObserverCallback) {
      this.entry = { cb, targets: new Set() };
      observers.push(this.entry);
    }
    observe(el: Element) {
      this.entry.targets.add(el);
    }
    unobserve(el: Element) {
      this.entry.targets.delete(el);
    }
    disconnect() {
      this.entry.targets.clear();
    }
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
(dom.window as unknown as { ResizeObserver: unknown }).ResizeObserver = replacements.ResizeObserver;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 800 });
installTranscriptScrollHeight(dom.window);
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
const origRect = dom.window.HTMLElement.prototype.getBoundingClientRect;
dom.window.HTMLElement.prototype.getBoundingClientRect = function () {
  const rowId = this.getAttribute?.("data-row-id");
  const testId = this.querySelector?.("[data-height-key]")?.getAttribute("data-height-key");
  const h = (testId ? rowHeights.get(testId) : undefined) ?? (rowId ? rowHeights.get(rowId) : undefined);
  if (h !== undefined) {
    return { top: 0, bottom: h, left: 0, right: 760, width: 760, height: h, x: 0, y: 0, toJSON() {} } as DOMRect;
  }
  return origRect.call(this);
};

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");

afterAll(async () => {
  dom.window.HTMLElement.prototype.getBoundingClientRect = origRect;
  await teardownDom(saved, { window: dom.window, scope });
});

const parseTop = (el: HTMLElement): number => {
  const t = el.style.transform || el.style.top || "";
  const m = /translateY\((-?[\d.]+)px\)/.exec(t) ?? /(-?[\d.]+)px/.exec(t);
  return m ? Number(m[1]) : Number.NaN;
};

const fireResizeObserver = async () => {
  await act(async () => {
    for (const obs of observers) {
      const targets = [...obs.targets].filter((t) => t.isConnected);
      if (targets.length === 0) continue;
      const entries = targets.map((target) => ({
        target,
        borderBoxSize: [{ blockSize: target.getBoundingClientRect().height }],
      })) as unknown as ResizeObserverEntry[];
      obs.cb(entries, {} as ResizeObserver);
    }
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
};

test("echoing an optimistic prompt with row.frame keeps its measured height and still responds to later resizes", async () => {
  rowHeights.clear();
  rowHeights.set("u1", 44);
  rowHeights.set("r1", 80);
  rowHeights.set("p2-bubble", 180);
  rowHeights.set("thinking-live", 28);

  const TestRow = ({ row }: { row: AcpmuxRow }) => (
    <div data-height-key={row.id === "local-p2" || row.id === "u-2" ? "p2-bubble" : row.id}>{row.text ?? row.kind}</div>
  );
  const registry = { user: TestRow, assistant: TestRow, thinking: TestRow } as never;
  const root = createRoot(dom.window.document.getElementById("root")!);

  const base: AcpmuxRow[] = [
    { id: "u1", kind: "user", text: "First prompt", version: 1, at: 1 },
    { id: "r1", kind: "assistant", text: "First reply", version: 1, at: 1 },
  ];
  const commit1: AcpmuxRow[] = [
    ...base,
    {
      id: "local-p2",
      kind: "user",
      text: "Short text with attachment",
      promptId: "p2",
      pending: true,
      version: 1,
      at: 2,
    },
    { id: "thinking-live", frame: "live:p2", kind: "thinking", text: "", version: 1, at: 2 },
  ];
  const commit2: AcpmuxRow[] = [
    ...base,
    {
      id: "u-2",
      frame: "local-p2",
      kind: "user",
      text: "Short text with attachment",
      promptId: "p2",
      version: 1,
      at: 2,
    },
    { id: "thinking-live", frame: "live:p2", kind: "thinking", text: "", version: 1, at: 2 },
  ];

  const render = (rows: AcpmuxRow[], sends: number, working: boolean) =>
    act(async () => {
      root.render(
        <VirtualTranscript
          rows={rows}
          registry={registry}
          sessionId="session-1"
          sends={sends}
          working={working}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await new Promise((resolve) => setTimeout(resolve, 0));
    });

  try {
    await render(base, 0, false);
    await render(commit1, 1, true);
    await fireResizeObserver();

    const promptEl1 = dom.window.document.querySelector<HTMLElement>('[data-row-id="local-p2"]')!;
    const liveEl1 = dom.window.document.querySelector<HTMLElement>('[data-row-id="thinking-live"]')!;
    const promptTop1 = parseTop(promptEl1);
    const liveTop1 = parseTop(liveEl1);
    expect(liveTop1 - promptTop1).toBeGreaterThanOrEqual(180);

    // Server echo swaps row.id ("local-p2" -> "u-2") while keeping frame: "local-p2".
    // The DOM node does not remount and ResizeObserver does not fire again.
    await render(commit2, 1, true);

    const promptEl2 = dom.window.document.querySelector<HTMLElement>('[data-row-id="u-2"]')!;
    const liveEl2 = dom.window.document.querySelector<HTMLElement>('[data-row-id="thinking-live"]')!;
    expect(promptEl2).toBe(promptEl1);
    expect(parseTop(liveEl2)).toBe(liveTop1);
    expect(parseTop(liveEl2) - parseTop(promptEl2)).toBeGreaterThanOrEqual(180);

    // If the echoed bubble later changes height (e.g. pending footer leaves), ResizeObserver updates it.
    rowHeights.set("p2-bubble", 150);
    await fireResizeObserver();
    expect(parseTop(liveEl2)).toBe(liveTop1 - 30);
  } finally {
    await act(async () => root.unmount());
  }
});

test("new chat session adoption and keptKeys reload keep measured row heights via row.frame", async () => {
  rowHeights.clear();
  rowHeights.set("first-prompt", 160);
  rowHeights.set("first-reply", 210);
  rowHeights.set("thinking-live", 28);

  const TestRow = ({ row }: { row: AcpmuxRow }) => {
    const key =
      row.id === "local-p1" || row.id === "u-1"
        ? "first-prompt"
        : row.id === "r-old" || row.id === "r-new"
          ? "first-reply"
          : row.id;
    return <div data-height-key={key}>{row.text ?? row.kind}</div>;
  };
  const registry = { user: TestRow, assistant: TestRow, thinking: TestRow } as never;
  const root = createRoot(dom.window.document.getElementById("root")!);

  const render = (sessionId: string | undefined, rows: AcpmuxRow[], sends: number, working: boolean) =>
    act(async () => {
      root.render(
        <VirtualTranscript
          rows={rows}
          registry={registry}
          sessionId={sessionId}
          sends={sends}
          working={working}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await new Promise((resolve) => setTimeout(resolve, 0));
    });

  try {
    // New chat (sessionId undefined) sends first prompt.
    await render(
      undefined,
      [
        { id: "local-p1", kind: "user", text: "Start", promptId: "p1", pending: true, version: 1, at: 1 },
        { id: "thinking-live", frame: "live:p1", kind: "thinking", text: "", version: 1, at: 1 },
      ],
      1,
      true,
    );
    await fireResizeObserver();

    const liveBefore = parseTop(dom.window.document.querySelector<HTMLElement>('[data-row-id="thinking-live"]')!);
    const promptBefore = parseTop(dom.window.document.querySelector<HTMLElement>('[data-row-id="local-p1"]')!);
    expect(liveBefore - promptBefore).toBeGreaterThanOrEqual(160);

    // Session adopts "s-new" and echoes u-1 keeping frame: "local-p1", plus an assistant reply.
    await render(
      "s-new",
      [
        { id: "u-1", frame: "local-p1", kind: "user", text: "Start", promptId: "p1", version: 1, at: 1 },
        { id: "r-old", kind: "assistant", text: "Done", version: 1, at: 2 },
        { id: "thinking-live", frame: "live:p1", kind: "thinking", text: "", version: 1, at: 3 },
      ],
      1,
      true,
    );
    await fireResizeObserver();

    const promptAfterAdopt = parseTop(dom.window.document.querySelector<HTMLElement>('[data-row-id="u-1"]')!);
    const replyTop1 = parseTop(dom.window.document.querySelector<HTMLElement>('[data-row-id="r-old"]')!);
    const liveTop1 = parseTop(dom.window.document.querySelector<HTMLElement>('[data-row-id="thinking-live"]')!);
    expect(replyTop1 - promptAfterAdopt).toBeGreaterThanOrEqual(160);
    expect(liveTop1 - replyTop1).toBeGreaterThanOrEqual(210);

    // Reload reconciles r-old -> r-new with frame: "r-old" (keptKeys.ts): height 210 must not drop.
    await render(
      "s-new",
      [
        { id: "u-1", frame: "local-p1", kind: "user", text: "Start", promptId: "p1", version: 1, at: 1 },
        { id: "r-new", frame: "r-old", kind: "assistant", text: "Done", version: 1, at: 2 },
        { id: "thinking-live", frame: "live:p1", kind: "thinking", text: "", version: 1, at: 3 },
      ],
      1,
      true,
    );

    const replyTop2 = parseTop(dom.window.document.querySelector<HTMLElement>('[data-row-id="r-new"]')!);
    const liveTop2 = parseTop(dom.window.document.querySelector<HTMLElement>('[data-row-id="thinking-live"]')!);
    expect(replyTop2).toBe(replyTop1);
    expect(liveTop2).toBe(liveTop1);
  } finally {
    await act(async () => root.unmount());
  }
});
