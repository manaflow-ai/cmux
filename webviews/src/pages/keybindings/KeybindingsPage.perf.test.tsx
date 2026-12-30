// Regression coverage for KeybindingsPage search keystroke layout-thrash elimination:
// 1. Typing the first search keystroke (grouped -> flat) performs zero synchronous offsetHeight
//    reads during ref/layout commits (ResizeObserver borderBoxSize supplies exact measurements).
// 2. Slot indices (data-vindex, data-index, aria-rowindex) stay accurate across grouped <-> flat transitions.
// 3. scrollIntoView is skipped when row 0 is already at scrollTop === 0, and fires when stepping with ArrowDown.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { UiProvider } from "../../ui/UiProvider";
import { createStrings } from "../shared/i18n";
import stringsTable from "./generated/strings.json";
import { KeybindingsPage } from "./KeybindingsPage";
import { MockKeybindingsProvider } from "./mockProvider";
import { KeybindingsStore } from "./store";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/", pretendToBeVisual: true });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    ResizeObserver: class {
      private cb: ResizeObserverCallback;
      constructor(cb: ResizeObserverCallback) {
        this.cb = cb;
      }
      observe(target: Element) {
        const isScroll = target.classList?.contains("keys-scroll");
        const height = isScroll ? 600 : 46;
        const entry = {
          target,
          borderBoxSize: [{ blockSize: height, inlineSize: 800 }],
          contentBoxSize: [{ blockSize: height, inlineSize: 800 }],
          contentRect: { width: 800, height, top: 0, left: 0, bottom: height, right: 800 },
        } as unknown as ResizeObserverEntry;
        this.cb([entry], this as unknown as ResizeObserver);
      }
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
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

describe("KeybindingsPage search keystroke performance invariants", () => {
  test("switching grouped -> flat on first search key triggers zero synchronous offsetHeight reads and keeps slot indices valid", async () => {
    const provider = new MockKeybindingsProvider();
    const store = new KeybindingsStore(provider);
    const strings = createStrings(stringsTable, ["en"]);

    const scrolled: Element[] = [];
    const origScrollIntoView = dom.window.HTMLElement.prototype.scrollIntoView;
    dom.window.HTMLElement.prototype.scrollIntoView = function (this: HTMLElement) {
      scrolled.push(this);
    };

    const origOffsetHeight = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "offsetHeight");
    const origClientHeight = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientHeight");
    let offsetHeightReads = 0;
    Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList?.contains("keys-slot")) offsetHeightReads += 1;
        return this.classList?.contains("keys-scroll") ? 600 : 46;
      },
    });
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList?.contains("keys-scroll") ? 600 : 46;
      },
    });

    try {
      await store.start();
      container = document.createElement("div");
      document.body.appendChild(container);
      root = createRoot(container);

      await act(async () => {
        root!.render(
          <UiProvider container={container}>
            <KeybindingsPage store={store} strings={strings} />
          </UiProvider>,
        );
      });

      // Reset counters after initial mount.
      offsetHeightReads = 0;
      scrolled.length = 0;

      // First keystroke switches grouped -> flat.
      await act(async () => {
        store.setText("s");
      });

      expect(offsetHeightReads).toBe(0);
      // Row 0 is already at scrollTop === 0, so scrollIntoView is skipped on filtering.
      expect(scrolled.length).toBe(0);

      const slots = [...container.querySelectorAll<HTMLElement>(".keys-slot")];
      expect(slots.length).toBeGreaterThan(0);
      for (const slot of slots) {
        const vindex = slot.dataset.vindex;
        const row = slot.querySelector<HTMLElement>(":scope > .keys-row")!;
        expect(vindex).toBeDefined();
        expect(row.dataset.index).toBe(vindex);
        expect(row.getAttribute("aria-rowindex")).toBe(String(Number(vindex) + 2));
      }

      // Narrowing further keeps zero synchronous offsetHeight reads.
      await act(async () => {
        store.setText("sp");
      });
      expect(offsetHeightReads).toBe(0);

      // First ArrowDown selects row 0 (already at scrollTop === 0); second ArrowDown steps to row 1
      // and calls scrollIntoView({ block: "nearest" }).
      const input = container.querySelector<HTMLInputElement>(".keys-search")!;
      await act(async () => {
        input.dispatchEvent(new window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true }));
      });
      await act(async () => {
        input.dispatchEvent(new window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true }));
      });
      expect(scrolled.length).toBe(1);
    } finally {
      dom.window.HTMLElement.prototype.scrollIntoView = origScrollIntoView;
      if (origOffsetHeight) {
        Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", origOffsetHeight);
      } else {
        delete (dom.window.HTMLElement.prototype as { offsetHeight?: number }).offsetHeight;
      }
      if (origClientHeight) {
        Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", origClientHeight);
      } else {
        delete (dom.window.HTMLElement.prototype as { clientHeight?: number }).clientHeight;
      }
      store.stop();
    }
  });
});
