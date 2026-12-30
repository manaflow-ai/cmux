import { afterAll, afterEach, beforeAll, describe, expect, mock, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { EmojiMenu } = await importWithDom(() => import("../src/agent-session/acpmux/EmojiMenu"));
const { suggestionsAnchor } = await importWithDom(() => import("../src/agent-session/acpmux/newtab/suggestionsAnchor"));
const { dockClearSpans } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/dockClear"));
const { QueueScreen } = await importWithDom(() => import("../src/agent-session/acpmux/queue/QueueScreen"));
const { createComments } = await importWithDom(() => import("../src/agent-session/acpmux/queue/comments"));
const { setPaneLanguage } = await importWithDom(() => import("../src/agent-session/acpmux/i18n"));
const { PAGE_HIDDEN_ATTRIBUTE } = await importWithDom(() => import("../src/ui/spinnerClock"));

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: ReadonlyArray<readonly [string, boolean, unknown]> = [];
let activeRoots: Array<{ root: Root; host: HTMLElement }> = [];
let scrollCalls: Element[] = [];

function setPageHidden(hidden: boolean) {
  if (hidden) dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "true");
  else dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
}

async function flushMutations() {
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
  dom = new JSDOM("<!doctype html><html><body></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole: new VirtualConsole(),
  });
  dom.window.HTMLElement.prototype.scrollIntoView = function (this: HTMLElement) {
    scrollCalls.push(this);
  };
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, replacements);
  setPaneLanguage("en");
});

afterEach(async () => {
  setPageHidden(false);
  for (const { root, host } of activeRoots) {
    await act(async () => {
      root.unmount();
    });
    host.remove();
  }
  activeRoots = [];
  scrollCalls = [];
});

afterAll(async () => {
  await teardownDom(saved, { scope, window: dom.window });
});

describe("Wave 60 hidden-tab guards", () => {
  test("EmojiMenu defers caret positioning and scrollIntoView while hidden, then runs once on visible return", async () => {
    setPageHidden(true);
    const { host, root } = createHost();
    let frameReads = 0;
    host.getBoundingClientRect = () => {
      frameReads += 1;
      return {
        left: 20,
        right: 420,
        top: 100,
        bottom: 200,
        width: 400,
        height: 100,
        x: 20,
        y: 100,
        toJSON: () => ({}),
      } as DOMRect;
    };
    const matches = [
      { key: "smile", emoji: "😄", code: "smile", matched: 3, matchedAt: 0 },
      { key: "rocket", emoji: "🚀", code: "rocket", matched: 3, matchedAt: 0 },
    ];
    await act(async () => {
      root.render(
        <EmojiMenu look="caret" matches={matches} active={1} back={3} onHover={() => {}} onPick={() => {}} />,
      );
    });
    expect(frameReads).toBe(0);
    expect(scrollCalls.length).toBe(0);

    // Becoming visible runs caret positioning and scrollIntoView once.
    setPageHidden(false);
    await flushMutations();
    expect(frameReads).toBe(1);
    expect(scrollCalls.length).toBe(1);
    expect(scrollCalls[0]!.id).toBe("acpmux-emoji-1");
  });

  test("suggestionsAnchor returns cached rect with zero layout reads or lift sync while hidden", () => {
    const composer = dom.window.document.createElement("div");
    const box = dom.window.document.createElement("div");
    dom.window.document.body.append(composer, box);
    let syncCalls = 0;
    let composerReads = 0;
    let boxReads = 0;
    composer.getBoundingClientRect = () => {
      composerReads += 1;
      return {
        x: 10,
        y: 120,
        left: 10,
        right: 510,
        top: 120,
        bottom: 200,
        width: 500,
        height: 80,
        toJSON: () => ({}),
      } as DOMRect;
    };
    box.getBoundingClientRect = () => {
      boxReads += 1;
      return {
        x: 10,
        y: 130,
        left: 10,
        right: 510,
        top: 130,
        bottom: 196,
        width: 500,
        height: 66,
        toJSON: () => ({}),
      } as DOMRect;
    };
    const anchor = suggestionsAnchor(composer, box, {
      sync: () => {
        syncCalls += 1;
      },
      liveOffsetY: () => 0,
      remainingGrowthY: () => 0,
    });

    try {
      const visible = anchor.getBoundingClientRect();
      expect(visible.top).toBe(120);
      expect(syncCalls).toBe(1);
      expect(composerReads).toBe(1);
      expect(boxReads).toBe(1);

      setPageHidden(true);
      const hidden = anchor.getBoundingClientRect();
      expect(hidden.top).toBe(120);
      expect(hidden.bottom).toBe(visible.bottom);
      expect(syncCalls).toBe(1);
      expect(composerReads).toBe(1);
      expect(boxReads).toBe(1);
    } finally {
      composer.remove();
      box.remove();
    }
  });

  test("dockClearSpans returns empty spans with zero getBoundingClientRect calls while hidden", () => {
    const dock = dom.window.document.createElement("div");
    const clearRow = dom.window.document.createElement("div");
    clearRow.setAttribute("data-dock-clear", "");
    const card = dom.window.document.createElement("div");
    dock.append(clearRow, card);
    dom.window.document.body.append(dock);

    let reads = 0;
    clearRow.getBoundingClientRect = () => {
      reads += 1;
      return {
        top: 400,
        bottom: 430,
        height: 30,
        left: 0,
        right: 400,
        width: 400,
        x: 0,
        y: 400,
        toJSON: () => ({}),
      } as DOMRect;
    };
    card.getBoundingClientRect = () => {
      reads += 1;
      return {
        top: 438,
        bottom: 520,
        height: 82,
        left: 0,
        right: 400,
        width: 400,
        x: 0,
        y: 438,
        toJSON: () => ({}),
      } as DOMRect;
    };

    try {
      setPageHidden(true);
      expect(dockClearSpans(dock, 600)).toEqual([]);
      expect(reads).toBe(0);

      setPageHidden(false);
      const spans = dockClearSpans(dock, 600);
      expect(spans).toEqual([{ top: 200, bottom: 162 }]);
      expect(reads).toBe(2);
    } finally {
      dock.remove();
    }
  });

  test("QueueScreen defers row scrollIntoView while hidden and scrolls once on visible return", async () => {
    setPageHidden(true);
    const item = {
      id: "pr:https://example.com/acme/app/pull/412",
      kind: "pr" as const,
      sessionId: "s-pr",
      title: "Add retry to upload client",
      harness: "claude",
      ask: "acme/app #412 is ready for review",
      at: Date.now() - 60_000,
      impact: 3,
      impactReasons: ["costUsd:1.10"],
      score: 3.3,
      prUrl: "https://example.com/acme/app/pull/412",
    };
    const load = mock(async () => ({ items: [item] }));
    const { root } = createHost();
    await act(async () => {
      root.render(
        <QueueScreen
          load={load}
          answer={async () => "answered"}
          verdict={async () => {}}
          open={() => {}}
          exportAudit={async () => 0}
          comments={createComments()}
        />,
      );
    });
    await flushMutations();
    expect(scrollCalls.length).toBe(0);

    // Visible return scrolls the selected row into view once.
    setPageHidden(false);
    await flushMutations();
    expect(scrollCalls.length).toBe(1);
    expect(scrollCalls[0]!.id).toContain("wq-row-");
  });
});
