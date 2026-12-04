// Header tools fold instead of being cut off in a narrow pane (header/headerOverflow.ts).
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
// Base UI's menus read these window globals.
const windowKeys = [
  "HTMLElement",
  "Element",
  "Node",
  "ShadowRoot",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "ResizeObserver",
] as const;
const keys = ["window", "document", "navigator", "IS_REACT_ACT_ENVIRONMENT", ...windowKeys] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;
let doc: Document;
let paneWidth = 1000;
const observers = new Set<{ fire(): void }>();

beforeAll(() => {
  const { window } = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true });
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const source = window as unknown as Record<string, unknown>;
  for (const key of windowKeys)
    scope[key] =
      typeof source[key] === "function" && !/^[A-Z]/.test(key) ? (source[key] as Function).bind(window) : source[key];
  doc = window.document;
  // jsdom lays nothing out: the header is `paneWidth` wide, each tool button its 24px plus the 2px gap.
  scope.ResizeObserver = class {
    constructor(private readonly callback: (entries: unknown[]) => void) {
      observers.add(this);
    }
    observe() {}
    disconnect() {
      observers.delete(this);
    }
    fire() {
      this.callback([]);
    }
  };
  Object.defineProperty(window.HTMLElement.prototype, "clientWidth", {
    configurable: true,
    get(this: HTMLElement) {
      return this.classList.contains("acpmux-header") ? paneWidth : 0;
    },
  });
  window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
    // A shrinking button (useHeaderFold's edge) gives up its shrink, as the browser's layout would.
    const shrunk = [...this.querySelectorAll<HTMLElement>("[data-header-shrink]")].reduce(
      (sum, button) => sum + (Number.parseFloat(button.style.getPropertyValue("--acpmux-fold-shrink")) || 0),
      0,
    );
    const width = this.classList.contains("acpmux-header")
      ? paneWidth
      : this.querySelectorAll("button").length * 26 - shrunk;
    return { width, height: 24, x: 0, y: 0, top: 0, left: 0, right: width, bottom: 24, toJSON: () => ({}) } as DOMRect;
  };
});

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

const labels = () =>
  [...doc.querySelectorAll(".acpmux-chat-menu-popover .acpmux-chat-menu-item")].map(
    (row) => row.querySelector(".acpmux-chat-menu-label")?.textContent,
  );
const shown = () =>
  [...doc.querySelectorAll(".acpmux-header-tools [data-quick-action]")].map((button) =>
    button.getAttribute("data-quick-action"),
  );

// Leo 2026-10-24: "pay attention to the top icons. they're cut off here ... things dont get cut off,
// things look proper when you have multiple tabs". A pane too narrow for the header's buttons folds
// the trailing ones into "..." (still there, still running their split) instead of cutting them off
// at the pane's edge; widening the pane brings them back.
test("the fold count covers the overflow by whole buttons and does not depend on what is folded", async () => {
  const { headerFoldCount, HEADER_TOOL_PITCH } = await import("../src/agent-session/acpmux/header/headerOverflow");
  expect(headerFoldCount(200, 0, 300, 4)).toBe(0);
  expect(headerFoldCount(200, 0, 199, 4)).toBe(1);
  expect(headerFoldCount(200, 0, 200 - HEADER_TOOL_PITCH - 1, 4)).toBe(2);
  // The same full width measured with one already folded gives the same answer.
  expect(headerFoldCount(200 - HEADER_TOOL_PITCH, 1, 199, 4)).toBe(1);
  expect(headerFoldCount(200, 0, 0, 4)).toBe(4);
  expect(headerFoldCount(200, 0, 0, 0)).toBe(0);
  // A larger interface or the comfortable density widens the pitch: 32px buttons fold by 32s.
  expect(headerFoldCount(200, 0, 200 - 33, 4, 32)).toBe(2);
  expect(headerFoldCount(200 - 32, 1, 199, 4, 32)).toBe(1);
});

test("the measured pitch is a square tool's, never a text chip's ahead of it", async () => {
  const { measuredPitch, HEADER_TOOL_PITCH } = await import("../src/agent-session/acpmux/header/headerOverflow");
  // No gap set (jsdom computes none), so the pitch is the square's own width.
  const tools = document.createElement("div");
  const box = (width: number, attrs: Record<string, string>) => {
    const element = document.createElement("button");
    for (const [key, value] of Object.entries(attrs)) element.setAttribute(key, value);
    element.getBoundingClientRect = () => ({ width }) as DOMRect;
    tools.append(element);
    return element;
  };
  expect(measuredPitch(tools)).toBe(HEADER_TOOL_PITCH);
  box(140, { class: "acpmux-header-tool" }); // the worktree pill
  const more = box(28, { class: "acpmux-header-tool acpmux-header-more" });
  expect(measuredPitch(tools)).toBe(28);
  tools.insertBefore(box(32, { class: "acpmux-header-tool", "data-quick-action": "changes" }), more);
  expect(measuredPitch(tools)).toBe(32);
});

test("a narrow pane folds the trailing header buttons into the chat menu and a wide one shows them again", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ChatHeaderTools } = await import("../src/agent-session/acpmux/header/ChatHeaderTools");
  const { configureQuickActions } = await import("../src/agent-session/acpmux/header/quickActions");
  const { openPicker } = await import("../src/agent-session/acpmux/pickerOpeners");
  const runs: string[] = [];
  configureQuickActions({ quickActions: ["terminal", "browser", "splitDown"] });
  paneWidth = 1000;
  root = createRoot(doc.getElementById("root")!);
  act(() =>
    root!.render(
      <header className="acpmux-header">
        <div className="acpmux-handoff-header-tools">
          <ChatHeaderTools
            onTerminal={(mode) => runs.push(`terminal:${mode}`)}
            onSplitDown={(mode) => runs.push(`splitDown:${mode}`)}
            onBrowser={(mode) => runs.push(`browser:${mode}`)}
            summary={null}
            menu={() => [{ key: "rename", label: "Rename", icon: "folder", onSelect: () => runs.push("rename") }]}
          />
        </div>
      </header>,
    ),
  );
  const resize = (width: number) => {
    paneWidth = width;
    // Each observer measures again, as the header's and the tools' resizes would make it.
    for (let pass = 0; pass < 3; pass++) act(() => observers.forEach((observer) => observer.fire()));
  };
  expect(shown()).toEqual(["terminal", "browser", "splitDown"]);

  // One pixel short: the trailing button shrinks by that pixel and stays (Leo, 2026-11-29: "its browser icon then
  // terminal icon should gradually just shrink out of view"), so the row follows the divider step by step.
  const shrinking = () => doc.querySelector<HTMLElement>(".acpmux-header-tools [data-header-shrink]");
  resize(120 + 4 * 26 - 1);
  expect(shown()).toEqual(["terminal", "browser", "splitDown"]);
  expect(shrinking()?.getAttribute("data-quick-action")).toBe("splitDown");
  expect(shrinking()?.style.getPropertyValue("--acpmux-fold-shrink")).toBe("1px");
  // Room for the leading reserve, "..." and two of the three buttons: the third is folded whole.
  resize(120 + 3 * 26);
  expect(shown()).toEqual(["terminal", "browser"]);
  expect(shrinking()).toBeNull();
  await act(async () => void openPicker("Chat actions"));
  expect(labels()[0]).toBe("Split Down");
  expect(labels()).toContain("Rename");
  const rows = () => [...doc.querySelectorAll<HTMLElement>(".acpmux-chat-menu-popover .acpmux-chat-menu-item")];
  await act(async () => rows()[0].click());
  expect(runs).toEqual(["splitDown:toggle"]);

  // Narrower still: every button folds, "..." stays.
  resize(120 + 26);
  expect(shown()).toEqual([]);
  expect(doc.querySelector(".acpmux-header-tools [aria-label='Chat actions']")).not.toBeNull();
  await act(async () => void openPicker("Chat actions"));
  expect(labels().slice(0, 3)).toEqual(["Terminal", "Browser", "Split Down"]);

  // Wide again: the buttons are back and "..." no longer lists them.
  resize(1000);
  expect(shown()).toEqual(["terminal", "browser", "splitDown"]);
  await act(async () => void openPicker("Chat actions"));
  expect(labels()).not.toContain("Split Down");
  act(() => root?.unmount());
  root = undefined;
  configureQuickActions({});
});

// Goal chat-attach-p95: the fold read the header in its layout effect, which forced a layout of the
// whole page in the middle of a chat's first commit (about 19 ms of an attach). The read now waits
// for the observer's first report, which the browser sends after its own layout and before the
// paint, and the fold commits right there, so a header that does not fit is never drawn unfolded.
test("mounting reads no layout; the observer's first report folds before control returns", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ChatHeaderTools } = await import("../src/agent-session/acpmux/header/ChatHeaderTools");
  const { configureQuickActions } = await import("../src/agent-session/acpmux/header/quickActions");
  configureQuickActions({ quickActions: ["terminal", "browser", "splitDown"] });
  paneWidth = 120 + 3 * 26;
  const proto = doc.defaultView!.HTMLElement.prototype;
  const rect = proto.getBoundingClientRect;
  let reads = 0;
  proto.getBoundingClientRect = function (this: HTMLElement) {
    reads++;
    return rect.call(this);
  };
  root = createRoot(doc.getElementById("root")!);
  act(() =>
    root!.render(
      <header className="acpmux-header">
        <div className="acpmux-handoff-header-tools">
          <ChatHeaderTools
            onTerminal={() => {}}
            onSplitDown={() => {}}
            onBrowser={() => {}}
            summary={null}
            menu={() => []}
          />
        </div>
      </header>,
    ),
  );
  expect(reads).toBe(0);
  expect(observers.size).toBeGreaterThan(0);
  // One report, outside act: the fold is in the DOM as soon as the callback returns.
  scope.IS_REACT_ACT_ENVIRONMENT = false;
  [...observers][0].fire();
  scope.IS_REACT_ACT_ENVIRONMENT = true;
  expect(shown()).toEqual(["terminal", "browser"]);
  proto.getBoundingClientRect = rect;
  act(() => root?.unmount());
  root = undefined;
  configureQuickActions({});
});

// Leo, 2026-11-29: "it just simply doesnt follow the divider when moving" and "its browser icon then terminal icon
// should gradually just shrink out of view, leaving only the session info, then leaving only hte ellipsis". Every
// pixel of overflow comes off the row: whole items fold, the next one shrinks by the rest.
test("the fold plan takes exactly the overflow off the row, whole items first", async () => {
  const { headerFoldPlan } = await import("../src/agent-session/acpmux/header/headerOverflow");
  expect(headerFoldPlan(0, 3, 26)).toEqual({ fold: 0, shrink: 0 });
  expect(headerFoldPlan(-5, 3, 26)).toEqual({ fold: 0, shrink: 0 });
  expect(headerFoldPlan(1, 3, 26)).toEqual({ fold: 0, shrink: 1 });
  expect(headerFoldPlan(26, 3, 26)).toEqual({ fold: 1, shrink: 0 });
  expect(headerFoldPlan(40, 3, 26)).toEqual({ fold: 1, shrink: 14 });
  // Past every item only "..." is left: nothing more to shrink.
  expect(headerFoldPlan(500, 3, 26)).toEqual({ fold: 3, shrink: 0 });
  for (let over = 0; over < 78; over += 0.5) {
    const plan = headerFoldPlan(over, 3, 26);
    expect(plan.fold * 26 + plan.shrink).toBe(over);
  }
});

// The panel toggle (Session Info) can be wider than a quick action's square: its own share folds it, so it never
// comes back into a row it does not fit and folds again a frame later.
test("the fold plan takes each item's own share", async () => {
  const { headerFoldPlan } = await import("../src/agent-session/acpmux/header/headerOverflow");
  expect(headerFoldPlan(30, 3, [26, 26, 40])).toEqual({ fold: 1, shrink: 4 });
  expect(headerFoldPlan(52, 3, [26, 26, 40])).toEqual({ fold: 2, shrink: 0 });
  expect(headerFoldPlan(91, 3, [26, 26, 40])).toEqual({ fold: 2, shrink: 39 });
  expect(headerFoldPlan(92, 3, [26, 26, 40])).toEqual({ fold: 3, shrink: 0 });
});
