// l10n-allow-file: test fixture chart source, not shipped UI.
// A drawn chart or diagram offers Save: its SVG goes to the host's save panel (`pane.saveFile`, kind svg),
// and is copied instead where the host has none. Nothing is offered before the chart is drawn.
import { afterAll, afterEach, beforeEach, expect, jest, mock, test } from "bun:test";
import { settleReact } from "../../../../test/support/domTeardown";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import * as clipboard from "./clipboard";
import * as diagrams from "../../../pages/markdown/diagrams";
import { setNativeHost } from "../native";

type Call = { method: string; params: Record<string, unknown> };
const calls: Call[] = [];
let hostSaves = true;
let drawGate: Promise<void> = Promise.resolve();
// The host, through the page's own seam for an injected host (a module mock of ../native would stay
// in place for every later test file).
const host = async (method: string, params: Record<string, unknown>) => {
  calls.push({ method, params });
  if (!hostSaves) throw new Error("no host");
  return true;
};
// mock.module replaces a module for the rest of the bun process: the real ones go back after this file.
const realDiagrams = { ...diagrams };
const realClipboard = { ...clipboard };
afterAll(async () => {
  await mock.module("../../../pages/markdown/diagrams", () => realDiagrams);
  await mock.module("./clipboard", () => realClipboard);
});
await mock.module("../../../pages/markdown/diagrams", () => ({
  DiagramLibraries: class {},
  renderMermaid: async (_libs: unknown, _source: string, target: HTMLElement) => {
    await drawGate;
    target.innerHTML = '<svg viewBox="0 0 10 10"><rect width="10" height="10"/></svg>';
  },
  renderVega: async () => undefined,
  cancelDiagram: () => undefined,
}));
const copied: string[] = [];
await mock.module("./clipboard", () => ({ ...clipboard, copyText: async (text: string) => void copied.push(text) }));
const { DiagramBlock } = await import("./DiagramBlock");
const { COPIED_MS } = await import("./copyButtonModel");

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const GLOBALS = ["window", "document", "navigator", "HTMLElement", "Node", "XMLSerializer", "IS_REACT_ACT_ENVIRONMENT"];

beforeEach(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { url: "cmux-page://cmux.agent/" });
  for (const key of GLOBALS) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node,
    XMLSerializer: dom.window.XMLSerializer,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
  calls.length = 0;
  copied.length = 0;
  hostSaves = true;
  drawGate = Promise.resolve();
  setNativeHost(host);
});

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  setNativeHost(undefined);
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  dom?.window.close();
});

const settle = () => act(async () => void (await new Promise((resolve) => setTimeout(resolve, 0))));
const saveButton = () => container.querySelector<HTMLButtonElement>('button[aria-label="Save"]');

test("a drawn diagram saves its SVG through the host's save panel", async () => {
  await act(async () => root!.render(<DiagramBlock lang="mermaid" code="graph TD; A-->B" />));
  await settle();
  expect(saveButton()).not.toBeNull();
  await act(async () => saveButton()!.click());
  expect(calls).toHaveLength(1);
  expect(calls[0]!.method).toBe("pane.saveFile");
  expect(calls[0]!.params.kind).toBe("svg");
  expect(String(calls[0]!.params.text)).toContain('xmlns="http://www.w3.org/2000/svg"');
  expect(String(calls[0]!.params.text)).toContain("<rect");
  expect(copied).toEqual([]);
});

test("a host that cannot save gets the SVG on the clipboard instead", async () => {
  hostSaves = false;
  await act(async () => root!.render(<DiagramBlock lang="mermaid" code="graph TD; A-->B" />));
  await settle();
  await act(async () => saveButton()!.click());
  await settle();
  expect(copied).toHaveLength(1);
  expect(copied[0]).toContain("<svg");
});

test("nothing is offered before the chart is drawn", async () => {
  let release: () => void = () => undefined;
  drawGate = new Promise((resolve) => (release = resolve));
  await act(async () => root!.render(<DiagramBlock lang="mermaid" code="graph TD; A-->B" />));
  await settle();
  expect(saveButton()).toBeNull();
  release();
  await settle();
  expect(saveButton()).not.toBeNull();
});

test("Saved confirmation resets back to Save after COPIED_MS instead of staying stuck", async () => {
  await act(async () => root!.render(<DiagramBlock lang="mermaid" code="graph TD; A-->B" />));
  await settle();
  jest.useFakeTimers();
  try {
    await act(async () => saveButton()!.click());
    expect(container.querySelector('button[aria-label="Saved"]')).not.toBeNull();
    await act(async () => {
      jest.advanceTimersByTime(COPIED_MS);
    });
    expect(container.querySelector('button[aria-label="Saved"]')).toBeNull();
    expect(saveButton()).not.toBeNull();
  } finally {
    jest.useRealTimers();
  }
});
