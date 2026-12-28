import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { resetUnreadForTest } from "../conversation/unreadState";
import { type AcpmuxRow, type PlacedLayout, SINCE_DIVIDER } from "../model";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let hadExperiments = false;
let prevExperiments: unknown;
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
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    localStorage: win.localStorage,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
  hadExperiments = "cmuxExperiments" in scope;
  prevExperiments = scope.cmuxExperiments;
});

afterEach(async () => {
  if (hadExperiments) scope.cmuxExperiments = prevExperiments;
  else delete scope.cmuxExperiments;
  resetUnreadForTest();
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

describe("useListJumpUp Escape IME guards", () => {
  test("ignores IME Escape (isComposing / keyCode 229) and modified Escape while jumpBackHeld; jumps back on plain Escape", async () => {
    globalThis.cmuxExperiments = { "jump-up": "on" };
    const { useListJumpUp } = await import("./useListJumpUp");
    const scrolled: string[] = [];
    const rows = [
      { id: SINCE_DIVIDER, kind: "since" },
      { id: "r2", kind: "assistant", text: "there" },
    ] as unknown as AcpmuxRow[];
    const tops = [0, 1000];
    const layout = {
      geometry: {
        topAt: (index: number) => tops[index] ?? 0,
        heightAt: () => 100,
      },
      totalHeight: 1100,
    } as unknown as PlacedLayout;

    let pressUpFn: (() => void) | undefined;
    let held = false;
    function Harness() {
      const scroller = useRef<HTMLElement | null>(null);
      const res = useListJumpUp(
        {
          following: true,
          place: () => ({ rowId: "r2", offset: 0 }),
          placeUnder: () => undefined,
          showsPoint: () => false,
          watch: () => () => {},
          scrollToRow: (rowId) => {
            scrolled.push(rowId);
            return true;
          },
        },
        scroller,
        {
          rows,
          layout,
          viewHeight: 400,
          sessionId: "sess-jump-1",
          jumpButton: true,
          promptAuthor: undefined,
          sinceKey: "k1",
          sinceRow: rows[0],
          latestShown: false,
          sends: 0,
          toLatest: () => {},
          left: () => {},
        },
      );
      pressUpFn = res.pressUp;
      held = res.jumpBackHeld;
      return null;
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness />);
    });

    await act(async () => {
      pressUpFn?.();
    });
    expect(held).toBe(true);
    expect(scrolled).toEqual([SINCE_DIVIDER]);

    await act(async () => {
      window.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      window.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      window.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      window.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(held).toBe(true);
    expect(scrolled).toEqual([SINCE_DIVIDER]);

    await act(async () => {
      window.dispatchEvent(keyEvent("Escape"));
    });
    expect(held).toBe(false);
    expect(scrolled).toEqual([SINCE_DIVIDER, "r2"]);
  });
});
