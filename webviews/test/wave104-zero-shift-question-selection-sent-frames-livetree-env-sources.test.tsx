import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { LiveTreePill } = await importWithDom(() => import("../src/agent-session/acpmux/header/LiveTreePill"));
const { QuestionCard } = await importWithDom(() => import("../src/agent-session/acpmux/question/QuestionCard"));
const { PAGE_HIDDEN_ATTRIBUTE } = await importWithDom(() => import("../src/ui/spinnerClock"));
const { setPaneLanguage } = await importWithDom(() => import("../src/agent-session/acpmux/i18n"));

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: ReadonlyArray<readonly [string, boolean, unknown]> = [];
let activeRoots: Array<{ root: Root; host: HTMLElement }> = [];

function setPageHidden(hidden: boolean) {
  Object.defineProperty(dom.window.document, "hidden", { value: hidden, configurable: true });
  Object.defineProperty(dom.window.document, "visibilityState", {
    value: hidden ? "hidden" : "visible",
    configurable: true,
  });
  if (hidden) dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "true");
  else dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

async function flush() {
  await act(async () => {
    await Promise.resolve();
    await Promise.resolve();
  });
}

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
    HTMLInputElement: dom.window.HTMLInputElement,
    HTMLButtonElement: dom.window.HTMLButtonElement,
    Node: dom.window.Node,
    Element: dom.window.Element,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(globals).map((k) => [k, Object.prototype.hasOwnProperty.call(scope, k), scope[k]] as const);
  for (const [k, v] of Object.entries(globals)) scope[k] = v;
  setPaneLanguage("en");
});

afterEach(async () => {
  setPageHidden(false);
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

describe("Wave 104 zero-shift pre-paint resets and hidden-tab focus guards", () => {
  test("QuestionCard defers arrival focus while hidden and focuses cleanly on visible return", async () => {
    setPageHidden(true);
    const { host, root } = createHost();
    const question = {
      id: "q-wave104",
      source: "acpmux",
      state: { kind: "pending" },
      items: [
        {
          id: "i-1",
          header: "Mode",
          prompt: "Pick an option",
          multiple: false,
          allowOther: false,
          options: [
            { id: "o-1", label: "Fast" },
            { id: "o-2", label: "Thorough" },
          ],
        },
      ],
    } as never;

    await act(async () => {
      root.render(<QuestionCard question={question} onReply={() => {}} />);
    });
    await flush();

    // Must not focus while hidden
    expect(host.contains(dom.window.document.activeElement)).toBe(false);

    // Visible return focuses the highlighted row once
    setPageHidden(false);
    await flush();
    expect(host.contains(dom.window.document.activeElement)).toBe(true);
  });

  test("LiveTreePill clears stale status synchronously on frame 0 when readStatus changes while open", async () => {
    let resolveSecond!: (value: unknown) => void;
    const read1 = async () => ({ available: true, lanes: [{ name: "lane-old", verdict: "pass" }] });
    const read2 = () =>
      new Promise<unknown>((resolve) => {
        resolveSecond = resolve;
      });

    const { host, root } = createHost();
    await act(async () => {
      root.render(<LiveTreePill cwd="/repo" readStatus={read1} />);
    });
    const trigger = host.querySelector<HTMLButtonElement>("button");
    expect(trigger).not.toBeNull();
    await act(async () => {
      trigger?.click();
    });
    await flush();
    expect(dom.window.document.body.textContent ?? "").toContain("lane-old");

    // Re-render with a new readStatus callback while open: stale "lane-old" clears synchronously on frame 0
    await act(async () => {
      root.render(<LiveTreePill cwd="/repo" readStatus={read2} />);
    });
    expect(dom.window.document.body.textContent ?? "").not.toContain("lane-old");
    resolveSecond({ available: true, lanes: [{ name: "lane-new", verdict: "pass" }] });
    await flush();
    expect(dom.window.document.body.textContent ?? "").toContain("lane-new");
  });
});
