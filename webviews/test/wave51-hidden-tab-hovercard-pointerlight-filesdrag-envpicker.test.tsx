// l10n-allow-file: unit test fixtures for hidden-tab lifecycle guards in PointerLight, useHoverCard, and FilesStore.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { PageClient } from "../src/pages/shared/pageClient";
import { PointerLight } from "../src/ui/glass/engine/engineRenderer";
import { useHoverCard, type HoverCard } from "../src/agent-session/acpmux/chips/useHoverCard";
import { FilesStore } from "../src/pages/files/store";
import { teardownDom } from "./support/domTeardown";

const cleanups: (() => void | Promise<void>)[] = [];
afterEach(async () => {
  while (cleanups.length) {
    await cleanups.pop()?.();
  }
});

function setupDom(initialHidden = false) {
  const dom = new JSDOM('<!doctype html><div id="root"></div>', {
    url: "https://cmux.test/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  const doc = win.document;

  let hidden = initialHidden;
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });

  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "Element",
    "Node",
    "IS_REACT_ACT_ENVIRONMENT",
  ] as const;
  const saved = keys.map((k) => [k, k in scope, scope[k]] as const);

  Object.assign(scope, {
    window: win,
    document: doc,
    navigator: win.navigator,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    Node: win.Node,
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  cleanups.push(async () => {
    await teardownDom(saved, { window: win });
  });

  const setHidden = (next: boolean) => {
    hidden = next;
    doc.dispatchEvent(new win.Event("visibilitychange"));
  };

  return { dom, win, doc, setHidden };
}

describe("Wave 51: hidden-tab lifecycle guards in PointerLight, useHoverCard, and FilesStore", () => {
  test("PointerLight ignores hidden pointer events and resets intensity immediately on hide", () => {
    const env = setupDom(true);
    let wakeCalls = 0;
    const light = new PointerLight(() => {
      wakeCalls += 1;
    });
    light.attach(env.doc);
    cleanups.push(() => light.detach());

    // Hidden pointermove/pointerleave must never wake the glass render loop.
    env.doc.dispatchEvent(new env.win.MouseEvent("pointermove", { bubbles: true, clientX: 120, clientY: 80 }));
    env.doc.documentElement.dispatchEvent(new env.win.MouseEvent("pointerleave", { bubbles: true }));
    expect(wakeCalls).toBe(0);
    expect(light.value[2]).toBe(0);

    // Visible pointermove activates the light; stepping raises intensity, then hiding zeroes it immediately.
    env.setHidden(false);
    env.doc.dispatchEvent(new env.win.MouseEvent("pointermove", { bubbles: true, clientX: 120, clientY: 80 }));
    expect(wakeCalls).toBe(1);
    light.step();
    expect(light.value[2]).toBeGreaterThan(0);

    env.setHidden(true);
    expect(light.value[2]).toBe(0);
    expect(light.step()).toBe(false);
    expect(wakeCalls).toBe(1);

    // Returning to visible triggers one redraw so the cleared highlight repaints cleanly.
    env.setHidden(false);
    expect(wakeCalls).toBe(2);
  });

  test("useHoverCard skips hidden trigger starts and dismisses an open card immediately on page hide", async () => {
    const env = setupDom(true);
    let cardRef: HoverCard | undefined;

    function Probe() {
      const card = useHoverCard(0);
      cardRef = card;
      return (
        <button type="button" className="chip-trigger" {...card.trigger}>
          PR #1
        </button>
      );
    }

    const container = env.doc.getElementById("root")!;
    const root: Root = createRoot(container);
    cleanups.push(() => act(() => root.unmount()));

    await act(async () => {
      root.render(<Probe />);
    });

    const btn = container.querySelector<HTMLButtonElement>(".chip-trigger")!;
    let rectReads = 0;
    btn.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        left: 10,
        top: 10,
        right: 80,
        bottom: 30,
        width: 70,
        height: 20,
        x: 10,
        y: 10,
        toJSON: () => ({}),
      } as DOMRect;
    };

    // Hovering while hidden reads zero rects and never opens.
    await act(async () => {
      btn.dispatchEvent(new env.win.MouseEvent("pointerover", { bubbles: true, clientX: 20, clientY: 20 }));
    });
    expect(rectReads).toBe(0);
    expect(cardRef!.open).toBe(false);

    // Opening via startFocus while visible opens the card; hiding immediately closes it without window blur.
    env.setHidden(false);
    await act(async () => {
      cardRef!.startFocus(btn);
    });
    expect(cardRef!.open).toBe(true);
    expect(rectReads).toBeGreaterThan(0);

    await act(async () => {
      env.setHidden(true);
    });
    expect(cardRef!.open).toBe(false);

    // Even when a menu holds the card open, page hide overrides the menu hold and closes both.
    env.setHidden(false);
    await act(async () => {
      cardRef!.startFocus(btn);
      cardRef!.menuChanged(true);
    });
    expect(cardRef!.open).toBe(true);
    await act(async () => {
      env.setHidden(true);
    });
    expect(cardRef!.open).toBe(false);
  });

  test("FilesStore.startDrag clears draggingPath and unregisters drag listeners immediately on page hide", async () => {
    const env = setupDom(false);
    let resolveCall!: () => void;
    const client: PageClient = {
      call: <R,>() =>
        new Promise<R>((resolve) => {
          resolveCall = () => resolve(null as R);
        }),
      subscribe: async () => () => {},
      handle: () => () => {},
    };
    const store = new FilesStore(client);
    cleanups.push(() => resolveCall?.());

    store.startDrag("src/index.ts");
    expect(store.getSnapshot().draggingPath).toBe("src/index.ts");

    // Hiding the tab immediately ends the drag state without waiting for window blur or native reply.
    env.setHidden(true);
    expect(store.getSnapshot().draggingPath).toBeUndefined();
  });
});
