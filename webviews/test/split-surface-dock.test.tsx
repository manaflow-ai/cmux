// The split-only surface dock under the New Tab composer (#75699): four pills and a More menu of
// History, Bookmarks and Tasks. The pills are ui/Button and More is ui/Menu, which owns the menu's
// roles, keys, focus, outside press and Escape. The first three tests hold what the dock did when
// #75699 drew its own menu (they pass on that version too); the last holds the arrow keys the shared
// menu adds.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "MouseEvent",
  "KeyboardEvent",
  "FocusEvent",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

type Ran = string[];

async function render(ran: Ran): Promise<Document> {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  for (const key of KEYS) saved.set(key, scope[key]);
  const win = dom.window;
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    FocusEvent: win.FocusEvent,
    MutationObserver: win.MutationObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(Date.now()), 0),
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const { SplitSurfaceDock } = await import("../src/agent-session/acpmux/newtab/SplitSurfaceDock");
  const { UiProvider } = await import("../src/ui/UiProvider");
  const container = win.document.getElementById("root")!;
  root = createRoot(container);
  act(() =>
    root!.render(
      <UiProvider container={container}>
        <SplitSurfaceDock
          onOpenSurface={(surface) => ran.push(`surface:${surface}`)}
          onCreate={(kind) => ran.push(`create:${kind}`)}
        />
      </UiProvider>,
    ),
  );
  return win.document;
}

afterEach(async () => {
  if (root)
    await act(async () => {
      root!.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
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

/** One macrotask, inside act: React commits what the last event set. */
const tick = () =>
  act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });

/** A mouse pointer event as WebKit sends it (jsdom has no PointerEvent). */
function pointer(target: EventTarget, type: string) {
  const View = (target as Node).ownerDocument?.defaultView ?? dom!.window;
  const event = new View.MouseEvent(type, {
    bubbles: true,
    cancelable: true,
    button: 0,
    buttons: type === "pointerup" ? 0 : 1,
  });
  Object.defineProperties(event, { pointerId: { value: 1 }, pointerType: { value: "mouse" } });
  act(() => {
    target.dispatchEvent(event);
  });
}

function mouse(target: EventTarget, type: string, detail = 1) {
  const event = new dom!.window.MouseEvent(type, { bubbles: true, cancelable: true, button: 0, detail });
  act(() => {
    target.dispatchEvent(event);
  });
}

/** A whole mouse click: press, release, click. */
async function click(target: Element) {
  (target.ownerDocument as Document & { elementFromPoint(x: number, y: number): Element | null }).elementFromPoint =
    () => target;
  pointer(target, "pointerdown");
  mouse(target, "mousedown");
  pointer(target, "pointerup");
  mouse(target, "mouseup");
  mouse(target, "click");
  await tick();
}

async function key(doc: Document, name: string) {
  const target = doc.activeElement ?? doc.body;
  await act(async () => {
    target.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: name, bubbles: true, cancelable: true }));
  });
  await tick();
}

const button = (doc: Document, name: string) =>
  [...doc.querySelectorAll<HTMLButtonElement>("button")].find((node) => node.textContent?.trim() === name)!;
const rows = (doc: Document) =>
  [...doc.querySelectorAll<HTMLElement>('[role="menu"] [role="menuitem"]')].map((row) => row.textContent?.trim());
const row = (doc: Document, name: string) =>
  [...doc.querySelectorAll<HTMLElement>('[role="menuitem"]')].find((node) => node.textContent?.trim() === name)!;
const highlighted = (doc: Document) =>
  doc.querySelector<HTMLElement>('[role="menuitem"][data-highlighted]')?.textContent?.trim();

test("the dock is a toolbar of File Viewer, Terminal, Browser, Diff Viewer and More; each pill opens its surface", async () => {
  const ran: Ran = [];
  const doc = await render(ran);
  const toolbar = doc.querySelector('[role="toolbar"]')!;
  expect(toolbar.getAttribute("aria-label")).toBe("Open surface in split");
  expect([...toolbar.querySelectorAll("button")].map((node) => node.textContent?.trim())).toEqual([
    "File Viewer",
    "Terminal",
    "Browser",
    "Diff Viewer",
    "More",
  ]);
  for (const pill of [...toolbar.querySelectorAll("button")]) expect(pill.getAttribute("type")).toBe("button");
  for (const name of ["File Viewer", "Terminal", "Browser", "Diff Viewer"]) await click(button(doc, name));
  expect(ran).toEqual(["surface:files", "create:terminal", "create:browser", "surface:diff"]);
  expect(doc.querySelector('[role="menu"]')).toBeNull();
});

test("the dock: More opens a menu of History, Bookmarks and Tasks; a pick opens it and closes the menu", async () => {
  const ran: Ran = [];
  const doc = await render(ran);
  const more = button(doc, "More");
  expect(more.getAttribute("aria-haspopup")).toBe("menu");
  expect(more.getAttribute("aria-expanded")).toBe("false");
  await click(more);
  expect(more.getAttribute("aria-expanded")).toBe("true");
  expect(rows(doc)).toEqual(["History", "Bookmarks", "Tasks"]);
  expect(ran).toEqual([]);
  await click(row(doc, "Bookmarks"));
  expect(ran).toEqual(["surface:bookmarks"]);
  expect(more.getAttribute("aria-expanded")).toBe("false");

  for (const [name, surface] of [
    ["History", "history"],
    ["Tasks", "tasks"],
  ] as const) {
    await click(more);
    await click(row(doc, name));
    expect(ran.at(-1)).toBe(`surface:${surface}`);
    expect(more.getAttribute("aria-expanded")).toBe("false");
  }
});

test("the dock: Escape and a second press on More close the menu without opening anything", async () => {
  const ran: Ran = [];
  const doc = await render(ran);
  const more = button(doc, "More");
  await click(more);
  expect(rows(doc)).toEqual(["History", "Bookmarks", "Tasks"]);
  await key(doc, "Escape");
  expect(more.getAttribute("aria-expanded")).toBe("false");
  expect(doc.querySelector('[role="menu"]')).toBeNull();

  await click(more);
  expect(more.getAttribute("aria-expanded")).toBe("true");
  await click(more);
  expect(more.getAttribute("aria-expanded")).toBe("false");
  expect(ran).toEqual([]);
});

test("More's menu (ui/Menu) takes the arrow keys: Down and Up move the highlight, Return opens the row", async () => {
  const ran: Ran = [];
  const doc = await render(ran);
  const more = button(doc, "More");
  await click(more);
  const order = ["History", "Bookmarks", "Tasks"];
  await key(doc, "ArrowDown");
  const first = order.indexOf(highlighted(doc) ?? "");
  expect(first).toBeGreaterThanOrEqual(0);
  if (first === order.length - 1) await key(doc, "ArrowUp");
  else await key(doc, "ArrowDown");
  const next = order.indexOf(highlighted(doc) ?? "");
  expect(Math.abs(next - first)).toBe(1);
  await key(doc, "Enter");
  expect(ran).toEqual([`surface:${order[next]!.toLowerCase()}`]);
  expect(more.getAttribute("aria-expanded")).toBe("false");
});
