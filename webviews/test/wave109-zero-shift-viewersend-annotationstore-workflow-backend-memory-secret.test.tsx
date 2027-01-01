import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { createViewerAnnotationStore, useViewerOverlayStore } = await importWithDom(
  () => import("../src/annotations/viewerAnnotationStore"),
);

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: ReadonlyArray<readonly [string, boolean, unknown]> = [];
let activeRoots: Array<{ root: Root; host: HTMLElement }> = [];

function createHost(): { host: HTMLDivElement; root: Root } {
  const host = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(host);
  const root = createRoot(host);
  activeRoots.push({ root, host });
  return { host, root };
}

beforeAll(() => {
  const virtualConsole = new VirtualConsole();
  dom = new JSDOM("<!doctype html><html><body></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole,
  });
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node,
    Element: dom.window.Element,
    Event: dom.window.Event,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(globals).map((k) => [k, Object.prototype.hasOwnProperty.call(scope, k), scope[k]] as const);
  for (const [k, v] of Object.entries(globals)) scope[k] = v;
});

afterEach(async () => {
  for (const entry of activeRoots.splice(0)) {
    await act(async () => {
      entry.root.unmount();
    });
    entry.host.remove();
  }
  dom.window.document.body.innerHTML = "";
});

afterAll(async () => {
  await teardownDom(saved, { scope, window: dom.window });
});

describe("Wave 109 zero-shift pre-paint resets", () => {
  test("useViewerOverlayStore closes editing synchronously on frame 0 when the edited annotation is removed", async () => {
    type Ann = {
      id: string;
      text: string;
      source: { messageId: string; startOffset: number; endOffset: number };
      where: { kind: string; path: string };
    };
    type Cand = { rect: DOMRect; id: string };
    const store = createViewerAnnotationStore<Ann, undefined>((item) =>
      item && typeof (item as Ann).id === "string" ? (item as Ann) : undefined,
    );
    let latestOverlay!: ReturnType<typeof useViewerOverlayStore<Ann, Cand, undefined>>;
    const editingSnapshots: Array<string | undefined> = [];

    function Probe() {
      const overlay = useViewerOverlayStore<Ann, Cand, undefined>(
        store,
        () => {},
        (candidate: Cand) => ({
          id: candidate.id,
          text: "hello",
          source: { messageId: "m-1", startOffset: 0, endOffset: 5 },
          where: { kind: "file", path: "a.ts" },
        }),
      );
      latestOverlay = overlay;
      editingSnapshots.push(overlay.draft.editing?.id);
      return <div>{overlay.draft.editing?.id ?? "none"}</div>;
    }

    const { root } = createHost();
    await act(async () => {
      root.render(<Probe />);
    });
    await act(async () => {
      latestOverlay.add({
        id: "ann-1",
        rect: {
          top: 0,
          left: 0,
          right: 10,
          bottom: 10,
          width: 10,
          height: 10,
          x: 0,
          y: 0,
          toJSON: () => ({}),
        } as DOMRect,
      });
    });
    expect(editingSnapshots.at(-1)).toBe("ann-1");

    // Remove the annotation externally -> editing must clear synchronously on frame 0
    editingSnapshots.length = 0;
    await act(async () => {
      store.change("ann-1", null);
    });
    expect(editingSnapshots.at(-1)).toBeUndefined();
  });
});
