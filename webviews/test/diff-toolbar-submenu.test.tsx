// l10n-allow-file: test fixture labels, not shipped UI.
// DiffToolbar hover submenus ("Committed >" commit list and "..." -> "Display >"):
// - Crossing the 4px gap between trigger and submenu is covered by a CSS hover bridge on the
//   unclipped anchor.
// - Brief diagonal leaves wait for HOVER_SUBMENU_CLOSE_GRACE_MS and cancel on re-enter.
// - Leaving while dragging (buttons !== 0, e.g. dragging the commits scrollbar thumb outside
//   the popup) never dismisses the submenu mid-drag.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "Element",
  "Node",
  "MouseEvent",
  "KeyboardEvent",
  "Event",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);

let dom: JSDOM;
let host: HTMLElement;
let root: Root | undefined;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    Event: dom.window.Event,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
  host = dom.window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

function createFakeTimers() {
  let nextId = 1;
  const pending = new Map<number, { fn: () => void; delayMs: number }>();
  return {
    timers: {
      set: (fn: () => void, delayMs: number) => {
        const id = nextId++;
        pending.set(id, { fn, delayMs });
        return id;
      },
      clear: (id: number) => {
        pending.delete(id);
      },
    },
    pendingCount: () => pending.size,
    delays: () => [...pending.values()].map((entry) => entry.delayMs),
    flushAll: () => {
      const entries = [...pending.entries()];
      pending.clear();
      for (const [, entry] of entries) entry.fn();
    },
  };
}

test("useHoverSubmenu keeps submenu open across brief diagonal leave and closes after grace", async () => {
  const { HOVER_SUBMENU_CLOSE_GRACE_MS, useHoverSubmenu } = await import("../src/ui/useHoverSubmenu");
  const clock = createFakeTimers();
  let api!: ReturnType<typeof useHoverSubmenu>;

  function Harness() {
    api = useHoverSubmenu({ timers: clock.timers });
    return <div data-open={api.open ? "1" : "0"} />;
  }

  root = createRoot(host);
  act(() => root!.render(<Harness />));
  expect(api.open).toBe(false);

  act(() => api.onMouseEnter());
  expect(api.open).toBe(true);

  // Brief leave schedules close after grace instead of slamming shut immediately.
  act(() => api.onMouseLeave({ buttons: 0 }));
  expect(api.open).toBe(true);
  expect(clock.delays()).toEqual([HOVER_SUBMENU_CLOSE_GRACE_MS]);

  // Re-entering before grace elapses cancels dismissal.
  act(() => api.onMouseEnter());
  expect(clock.pendingCount()).toBe(0);
  expect(api.open).toBe(true);

  // Leaving and letting grace elapse closes it.
  act(() => api.onMouseLeave({ buttons: 0 }));
  expect(api.open).toBe(true);
  act(() => clock.flushAll());
  expect(api.open).toBe(false);
});

test("useHoverSubmenu never dismisses mid-drag while a mouse button is held", async () => {
  const { useHoverSubmenu } = await import("../src/ui/useHoverSubmenu");
  const clock = createFakeTimers();
  let api!: ReturnType<typeof useHoverSubmenu>;

  function Harness() {
    api = useHoverSubmenu({ timers: clock.timers });
    return <div data-open={api.open ? "1" : "0"} />;
  }

  root = createRoot(host);
  act(() => root!.render(<Harness />));
  act(() => api.onMouseEnter());
  expect(api.open).toBe(true);

  // Simulate dragging the scrollbar thumb outside the submenu (primary button still pressed).
  act(() => api.onMouseLeave({ buttons: 1 }));
  expect(api.open).toBe(true);
  expect(clock.pendingCount()).toBe(0);

  // Pointer re-enters before release: releasing mouse button keeps submenu open.
  act(() => api.onMouseEnter());
  act(() => {
    dom.window.dispatchEvent(new dom.window.MouseEvent("mouseup"));
  });
  expect(clock.pendingCount()).toBe(0);
  expect(api.open).toBe(true);

  // Now drag outside and release outside: closes only after release + grace.
  act(() => api.onMouseLeave({ buttons: 1 }));
  expect(api.open).toBe(true);
  expect(clock.pendingCount()).toBe(0);
  act(() => {
    dom.window.dispatchEvent(new dom.window.MouseEvent("mouseup"));
  });
  expect(api.open).toBe(true);
  expect(clock.pendingCount()).toBe(1);
  act(() => clock.flushAll());
  expect(api.open).toBe(false);
});

test("ViewMenuSubmenu sets bridge attributes, survives brief leave, and closes immediately on ArrowRight", async () => {
  const { ViewMenuSubmenu } = await import("../src/DiffToolbar");

  root = createRoot(host);
  act(() => {
    root!.render(
      <ViewMenuSubmenu icon="background" id="display" label="Display">
        <button type="button" role="menuitem" className="menu-item toolbar-menu-item">
          Word wrap
        </button>
      </ViewMenuSubmenu>,
    );
  });

  const anchor = host.querySelector<HTMLElement>(".toolbar-submenu-anchor")!;
  expect(anchor.getAttribute("data-submenu-side")).toBe("left");
  expect(anchor.hasAttribute("data-submenu-open")).toBe(false);

  // Hover opens submenu and enables the hover bridge.
  act(() => {
    anchor.dispatchEvent(new dom.window.MouseEvent("mouseover", { bubbles: true }));
  });
  expect(anchor.hasAttribute("data-submenu-open")).toBe(true);
  const submenu = anchor.querySelector<HTMLElement>(".toolbar-submenu")!;
  expect(submenu).not.toBeNull();

  // Leaving while dragging (buttons: 1) keeps submenu open.
  act(() => {
    anchor.dispatchEvent(new dom.window.MouseEvent("mouseout", { bubbles: true, buttons: 1 }));
  });
  expect(anchor.querySelector(".toolbar-submenu")).not.toBeNull();

  // Keyboard ArrowRight closes immediately without waiting on hover grace.
  act(() => {
    submenu.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }));
  });
  expect(anchor.querySelector(".toolbar-submenu")).toBeNull();
  expect(anchor.hasAttribute("data-submenu-open")).toBe(false);
});

test("styles.css defines unclipped hover bridges spanning the 4px gap on both submenu sides", () => {
  const css = fs.readFileSync(path.resolve(import.meta.dir, "../src/styles.css"), "utf8");
  expect(css).toMatch(
    /\.toolbar-submenu-anchor\[data-submenu-open\]::after\s*\{[^}]*left:\s*100%;[^}]*width:\s*10px;/s,
  );
  expect(css).toMatch(
    /\.toolbar-submenu-anchor\[data-submenu-open\]\[data-submenu-side="left"\]::after\s*\{[^}]*right:\s*100%;/s,
  );
});
