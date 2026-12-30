import { afterEach, beforeEach, describe, expect, jest, test } from "bun:test";
import { JSDOM } from "jsdom";
import { StrictMode, act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { noChat } from "../../gallery/fixtures/acpmux";
import { NewTabPage } from "./NewTabPage";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

let nextFrameId = 1;
const pendingFrames = new Map<number, FrameRequestCallback>();
let cancelledFrames: number[] = [];

beforeEach(() => {
  jest.useFakeTimers();
  nextFrameId = 1;
  pendingFrames.clear();
  cancelledFrames = [];

  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  const raf = (cb: FrameRequestCallback) => {
    const id = nextFrameId++;
    pendingFrames.set(id, cb);
    return id;
  };
  const caf = (id: number) => {
    cancelledFrames.push(id);
    pendingFrames.delete(id);
  };
  Object.assign(win, { requestAnimationFrame: raf, cancelAnimationFrame: caf });
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    MutationObserver: win.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.getOwnPropertyNames(win)) {
    if (
      /^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|PointerEvent|MouseEvent|FocusEvent)/.test(key) &&
      !(key in scope)
    ) {
      replacements[key] = (win as unknown as Record<string, unknown>)[key];
    }
  }
  for (const key of Object.keys(replacements)) saved.set(key, scope[key]);
  Object.assign(scope, replacements);
  container = win.document.getElementById("root")!;
  root = createRoot(container);
});

afterEach(async () => {
  jest.useRealTimers();
  if (root) {
    await act(async () => {
      root?.unmount();
    });
  }
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

describe("NewTabPage changeKind rAF and timer cleanup guards", () => {
  test("cancels prior rAF on rapid kind switches and cancels pending rAF on unmount without leaking timers", async () => {
    const snapshot = noChat();
    await act(async () => {
      root!.render(
        <StrictMode>
          <NewTabPage
            snapshot={snapshot}
            cwd="/Users/you/src/app"
            onSubmit={() => {}}
            onOpenSession={() => {}}
            onShowAll={() => {}}
          />
        </StrictMode>,
      );
    });

    const tabs = [...container.querySelectorAll<HTMLButtonElement>("button.acpmux-newtab-kind")];
    expect(tabs.length).toBeGreaterThanOrEqual(3);

    // Rapid switch from tab 0 -> tab 1 -> tab 2 before any rAF flushes.
    pendingFrames.clear();
    cancelledFrames = [];
    await act(async () => {
      tabs[1]!.click();
    });
    const firstFrameIds = [...pendingFrames.keys()];
    expect(firstFrameIds.length).toBeGreaterThanOrEqual(1);
    const kindFrame1 = firstFrameIds.at(-1)!;

    await act(async () => {
      tabs[2]!.click();
    });
    expect(cancelledFrames).toContain(kindFrame1);

    // Flush the active frame: data-kind-switch becomes set, then clears after 220ms.
    const framesToRun = [...pendingFrames.values()];
    pendingFrames.clear();
    await act(async () => {
      for (const cb of framesToRun) cb(16);
    });
    expect(container.querySelector("[data-kind-switch]")).toBeTruthy();

    await act(async () => {
      jest.advanceTimersByTime(220);
    });
    expect(container.querySelector("[data-kind-switch]")).toBeNull();

    // Switch again and unmount before rAF fires: rAF must be cancelled cleanly.
    pendingFrames.clear();
    cancelledFrames = [];
    await act(async () => {
      tabs[0]!.click();
    });
    const unmountFrameId = [...pendingFrames.keys()].at(-1)!;
    await act(async () => {
      root!.unmount();
    });
    root = undefined;
    expect(cancelledFrames).toContain(unmountFrameId);
    expect(pendingFrames.has(unmountFrameId)).toBe(false);
  });
});
