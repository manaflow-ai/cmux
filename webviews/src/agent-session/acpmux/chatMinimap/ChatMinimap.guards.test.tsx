import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { CHAT_MINIMAP_KEY, resetChatDisplayForTests, setChatDisplay } from "../chatDisplay";
import type { TranscriptLayout } from "../model";
import { ChatMinimap } from "./ChatMinimap";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  Object.defineProperty(win, "matchMedia", {
    configurable: true,
    value: (query: string) => ({
      matches: false,
      media: query,
      onchange: null,
      addEventListener() {},
      removeEventListener() {},
      addListener() {},
      removeListener() {},
      dispatchEvent() {
        return false;
      },
    }),
  });
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    MutationObserver: win.MutationObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: () => 1,
    cancelAnimationFrame: () => {},
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  resetChatDisplayForTests();
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("ChatMinimap scrollbar keyboard guards", () => {
  test("ignores defaultPrevented, IME, and modified scroll keys; scrolls on plain ArrowDown/Home", async () => {
    setChatDisplay({ [CHAT_MINIMAP_KEY]: true });
    const scrollerEl = document.createElement("div");
    Object.defineProperty(scrollerEl, "scrollHeight", { configurable: true, value: 2000 });
    Object.defineProperty(scrollerEl, "clientHeight", { configurable: true, value: 400 });
    // scroll-writer-ok: test fixture initial scroll offset
    scrollerEl.scrollTop = 100;
    const scrollerRef = createRef<HTMLElement | null>();
    scrollerRef.current = scrollerEl;

    const layout: TranscriptLayout = {
      tops: new Float64Array([0, 500]),
      heights: new Float64Array([500, 1500]),
      totalHeight: 2000,
    };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <ChatMinimap
          rows={[]}
          layout={layout}
          scroller={scrollerRef}
          viewportHeight={400}
          foot={400}
          width={1400}
          scrolls
        />,
      );
    });

    const scrollbar = container.querySelector<HTMLElement>('[role="scrollbar"]');
    expect(scrollbar).not.toBeNull();

    await act(async () => {
      for (const key of ["ArrowDown", "ArrowUp", "PageDown", "PageUp", "Home", "End"]) {
        const prevented = keyEvent(key);
        prevented.preventDefault();
        scrollbar!.dispatchEvent(prevented);
        scrollbar!.dispatchEvent(keyEvent(key, { isComposing: true }));
        scrollbar!.dispatchEvent(keyEvent(key, { keyCode: 229 }));
        scrollbar!.dispatchEvent(keyEvent(key, { metaKey: true }));
        scrollbar!.dispatchEvent(keyEvent(key, { ctrlKey: true }));
        scrollbar!.dispatchEvent(keyEvent(key, { altKey: true }));
        scrollbar!.dispatchEvent(keyEvent(key, { shiftKey: true }));
      }
    });
    expect(scrollerEl.scrollTop).toBe(100);

    const plainDown = keyEvent("ArrowDown");
    await act(async () => {
      scrollbar!.dispatchEvent(plainDown);
    });
    expect(plainDown.defaultPrevented).toBe(true);
    expect(scrollerEl.scrollTop).toBe(140);

    const plainHome = keyEvent("Home");
    await act(async () => {
      scrollbar!.dispatchEvent(plainHome);
    });
    expect(plainHome.defaultPrevented).toBe(true);
    expect(scrollerEl.scrollTop).toBe(0);
  });
});
