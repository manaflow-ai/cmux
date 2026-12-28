// l10n-allow-file: test fixture diagram source, not shipped UI.
import { afterAll, afterEach, beforeEach, expect, jest, mock, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import * as clipboard from "./clipboard";
import * as diagrams from "../../../pages/markdown/diagrams";
import { setNativeHost } from "../native";

const realDiagrams = { ...diagrams };
const realClipboard = { ...clipboard };
afterAll(async () => {
  await mock.module("../../../pages/markdown/diagrams", () => realDiagrams);
  await mock.module("./clipboard", () => realClipboard);
});

await mock.module("../../../pages/markdown/diagrams", () => ({
  DiagramLibraries: class {},
  renderMermaid: async (_libs: unknown, source: string, target: HTMLElement) => {
    target.innerHTML = `<svg viewBox="0 0 10 10"><title>${source}</title><rect width="10" height="10"/></svg>`;
  },
  renderVega: async () => undefined,
  cancelDiagram: () => undefined,
}));

const copied: string[] = [];
await mock.module("./clipboard", () => ({ ...clipboard, copyText: async (text: string) => void copied.push(text) }));

const { DiagramBlock } = await import("./DiagramBlock");
const { DiagramViewer } = await import("./DiagramViewer");
const { COPIED_MS } = await import("./copyButtonModel");

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
beforeEach(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { url: "cmux-page://cmux.agent/" });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    XMLSerializer: dom.window.XMLSerializer,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(replacements)) saved.set(key, scope[key]);
  Object.assign(scope, replacements);
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
  copied.length = 0;
});

afterEach(async () => {
  jest.useRealTimers();
  act(() => root?.unmount());
  root = undefined;
  setNativeHost(undefined);
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

const settle = () =>
  act(async () => {
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });

test("DiagramBlock deduplicates same-tick saves, drops stale saves on diagram change, and clears Saved on failed retry", async () => {
  const pending: Array<{ resolve: (ok: boolean) => void; reject: (err: Error) => void }> = [];
  setNativeHost(
    () =>
      new Promise<boolean>((resolve, reject) => {
        pending.push({ resolve, reject });
      }),
  );

  await act(async () => root!.render(<DiagramBlock lang="mermaid" code="graph TD; A-->B" />));
  await settle();

  const saveBtn = () => container.querySelector<HTMLButtonElement>('button[aria-label="Save"]');
  const savedBtn = () => container.querySelector<HTMLButtonElement>('button[aria-label="Saved"]');

  // Same-tick double click invokes pane.saveFile only once.
  await act(async () => {
    saveBtn()!.click();
    saveBtn()!.click();
  });
  expect(pending.length).toBe(1);

  // Updating diagram code invalidates the in-flight save from the prior diagram.
  await act(async () => root!.render(<DiagramBlock lang="mermaid" code="graph TD; C-->D" />));
  await settle();
  await act(async () => {
    pending[0]!.resolve(true);
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(savedBtn()).toBeNull();

  // Save #2 succeeds -> Saved, then #3 fails (falls back to copy) -> Saved clears immediately.
  jest.useFakeTimers();
  await act(async () => {
    saveBtn()!.click();
  });
  expect(pending.length).toBe(2);
  await act(async () => {
    pending[1]!.resolve(true);
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(savedBtn()).not.toBeNull();

  // Mid-timer start #3 (pending): #2's timer must still expire at COPIED_MS.
  await act(async () => {
    jest.advanceTimersByTime(COPIED_MS / 2);
  });
  await act(async () => {
    savedBtn()!.click();
  });
  expect(pending.length).toBe(3);
  await act(async () => {
    jest.advanceTimersByTime(COPIED_MS / 2);
  });
  expect(savedBtn()).toBeNull();

  await act(async () => {
    pending[2]!.reject(new Error("no host"));
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(copied.length).toBe(1);
  expect(savedBtn()).toBeNull();
});

test("DiagramBlock ignores modified clicks on the chart canvas", async () => {
  await act(async () => root!.render(<DiagramBlock lang="mermaid" code="graph TD; A-->B" />));
  await settle();
  const canvas = container.querySelector<HTMLElement>(".cv-diagram__chart")!;
  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }, { shiftKey: true }] as const) {
    act(() => {
      canvas.dispatchEvent(new dom!.window.MouseEvent("click", { bubbles: true, cancelable: true, ...mod }));
    });
    expect(dom!.window.document.querySelector(".acpmux-diagram-viewer")).toBeNull();
  }
});

test("DiagramViewer ignores Shift+Space while plain Space closes", () => {
  let closed = 0;
  const svg = dom!.window.document.createElementNS("http://www.w3.org/2000/svg", "svg") as unknown as SVGSVGElement;
  svg.setAttribute("viewBox", "0 0 10 10");
  act(() => {
    root!.render(
      <DiagramViewer
        svg={svg}
        title="Flow"
        onClose={() => {
          closed += 1;
        }}
      />,
    );
  });
  const stage = dom!.window.document.querySelector<HTMLElement>(".acpmux-image-viewer-stage")!;
  const shiftSpace = new dom!.window.KeyboardEvent("keydown", {
    key: " ",
    shiftKey: true,
    bubbles: true,
    cancelable: true,
  });
  act(() => {
    stage.dispatchEvent(shiftSpace);
  });
  expect(shiftSpace.defaultPrevented).toBe(false);
  expect(closed).toBe(0);

  const plainSpace = new dom!.window.KeyboardEvent("keydown", { key: " ", bubbles: true, cancelable: true });
  act(() => {
    stage.dispatchEvent(plainSpace);
  });
  expect(plainSpace.defaultPrevented).toBe(true);
  expect(closed).toBe(1);
});
