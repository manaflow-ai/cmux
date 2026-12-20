// Composer table editing: right-clicking a table cell opens table actions targeted at the exact
// clicked cell, and Cmd-A twice + Backspace deletes the whole table without leaving a ghost grid.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createRef } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "../../../test/support/domTeardown";
import { importWithDom } from "../../../test/support/importWithDom";
import { installNativeMenu, type NativeMenuRequest } from "../../ui/nativeMenu";
import { resetAnnotationStore } from "./annotations/annotationModel";
import type { ComposerHandle } from "./Composer";
import type { MarkdownFieldElement } from "./MarkdownField";

const { noChat } = await importWithDom(() => import("../../gallery/fixtures/acpmux"));
const { createRoot: createRootFn } = await import("react-dom/client");
const { Composer: ComposerComponent } = await importWithDom(() => import("./Composer"));

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "HTMLTableCellElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "Text",
  "DocumentFragment",
  "Range",
  "MouseEvent",
  "KeyboardEvent",
  "PointerEvent",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "localStorage",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  const { window } = dom;
  Object.assign(scope, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    HTMLTableCellElement: window.HTMLTableCellElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: window.Node,
    Element: window.Element,
    Text: window.Text,
    DocumentFragment: window.DocumentFragment,
    Range: window.Range,
    MouseEvent: window.MouseEvent,
    KeyboardEvent: window.KeyboardEvent,
    PointerEvent: window.MouseEvent,
    MutationObserver: window.MutationObserver,
    getComputedStyle: window.getComputedStyle.bind(window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    localStorage: window.localStorage,
  });
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  Object.assign(window.Range.prototype, {
    getClientRects: () => Object.assign([box()], { item: () => box() }),
    getBoundingClientRect: box,
  });
  host = window.document.getElementById("root")!;
});

afterEach(() => {
  installNativeMenu(null);
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  resetAnnotationStore();
});

afterAll(async () => {
  installNativeMenu(null);
  resetAnnotationStore();
  await teardownDom(saved, { window: dom.window, scope });
});

function Chips() {
  return null;
}

const settle = () =>
  act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });

async function until(ready: () => boolean, what: string) {
  // timeout: test-only wait for Milkdown editor mount in JSDOM
  const deadline = performance.now() + 10_000;
  while (!ready()) {
    if (performance.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await settle();
  }
}

async function mountComposer(initialMarkdown: string) {
  const sessionId = "s-table-edit-test";
  const snapshot = noChat([], {
    sessionId,
    isWorking: false,
    summary: {
      sessionId,
      harness: "claude",
      cwd: "/Users/you/src/app",
      turnCount: 0,
      steering: true,
    },
    queue: [],
  });
  const handle = createRef<ComposerHandle>();
  root = createRootFn(host);
  await act(async () =>
    root!.render(
      <ComposerComponent
        handle={handle}
        snapshot={snapshot}
        sessionId={sessionId}
        chips={Chips}
        onSend={() => true}
        onShell={() => undefined}
        onStop={() => {}}
        onProject={() => {}}
        onNewChat={() => {}}
      />,
    ),
  );
  await until(
    () => Boolean(host.querySelector<MarkdownFieldElement>(".acpmux-md-field")?.acpmuxMarkdownField),
    "editor",
  );
  const field = () => host.querySelector<MarkdownFieldElement>(".acpmux-md-field")!.acpmuxMarkdownField!;
  await act(async () => {
    field().type(initialMarkdown);
  });
  await until(() => Boolean(host.querySelector("table")), "table rendered");
  return { handle: handle.current!, field };
}

function menuLabels(): string[] {
  return [
    ...document.querySelectorAll('.ui-context-menu [role="menuitem"], .ui-context-menu [role="menuitemcheckbox"]'),
  ].map((el) => el.textContent?.trim() ?? "");
}

function clickMenuItem(label: string) {
  const item = [...document.querySelectorAll<HTMLButtonElement>(".ui-context-menu [role='menuitem']")].find(
    (el) => el.textContent?.trim() === label,
  );
  if (!item) throw new Error(`menu item not found: ${label} (have: ${menuLabels().join(", ")})`);
  act(() => {
    item.click();
  });
}

async function rightClick(target: Element) {
  await act(async () => {
    target.dispatchEvent(
      new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 24, clientY: 24, buttons: 2 }),
    );
  });
  await settle();
}

test("right-clicking a table cell exposes GFM-safe table actions and acts on the exact clicked cell", async () => {
  const { field } = await mountComposer("Intro\n\n| H1 | H2 |\n| --- | --- |\n| A1 | A2 |\n| B1 | B2 |");

  // Caret starts outside the table in "Intro".
  act(() => {
    field().setCaret(0);
  });

  // Right-clicking outside the table does NOT show table actions.
  const intro = host.querySelector(".ProseMirror > p")!;
  await rightClick(intro);
  expect(menuLabels()).not.toContain("Delete Table");
  expect(menuLabels()).not.toContain("Add Row Below");

  // Right-clicking header cell H1 hides Add Row Above and Delete Row.
  const h1 = [...host.querySelectorAll("th")].find((el) => el.textContent === "H1")!;
  await rightClick(h1);
  expect(menuLabels()).not.toContain("Add Row Above");
  expect(menuLabels()).not.toContain("Delete Row");
  expect(menuLabels()).toContain("Add Row Below");
  expect(menuLabels()).toContain("Add Column Left");
  expect(menuLabels()).toContain("Add Column Right");
  expect(menuLabels()).toContain("Delete Column");
  expect(menuLabels()).toContain("Delete Table");

  // Right-clicking body cell B2 (while caret was still in H1!) targets row B2 and deletes row B, not row A.
  const b2 = [...host.querySelectorAll("td")].find((el) => el.textContent === "B2")!;
  await rightClick(b2);
  expect(menuLabels()).toContain("Add Row Above");
  expect(menuLabels()).toContain("Delete Row");
  clickMenuItem("Delete Row");
  await settle();
  expect(field().value().trim()).toBe("Intro\n\n| H1 | H2 |\n| -- | -- |\n| A1 | A2 |");

  // Right-clicking A1 on the now 2-row table hides Delete Row (last body row) and lets Add Row Below / Delete Table work.
  const a1 = [...host.querySelectorAll("td")].find((el) => el.textContent === "A1")!;
  await rightClick(a1);
  expect(menuLabels()).not.toContain("Delete Row");
  clickMenuItem("Add Column Right");
  await settle();
  expect(field().value().trim()).toBe("Intro\n\n| H1 |    | H2 |\n| -- | -- | -- |\n| A1 |    | A2 |");

  const a2 = [...host.querySelectorAll("td")].find((el) => el.textContent === "A2")!;
  await rightClick(a2);
  clickMenuItem("Delete Table");
  await settle();
  expect(field().value().trim()).toBe("Intro");
}, 15_000);

test("native macOS context menu receives fresh table items when switching between non-table and table cells", async () => {
  const requests: NativeMenuRequest[] = [];
  let nextPick: string | null = null;
  installNativeMenu(async (request) => {
    requests.push(request);
    return { picked: nextPick };
  });

  const { field } = await mountComposer("Intro\n\n| H1 | H2 |\n| --- | --- |\n| A1 | A2 |\n| B1 | B2 |");
  const intro = host.querySelector(".ProseMirror > p")!;
  const b2 = [...host.querySelectorAll("td")].find((el) => el.textContent === "B2")!;

  // 1st right-click outside table: no table rows in native menu.
  nextPick = null;
  await rightClick(intro);
  expect(requests).toHaveLength(1);
  expect(requests[0]!.items.map((item) => item.id)).not.toContain("tableDeleteRow");

  // 2nd right-click inside B2: native menu immediately gets the table rows and executes Delete Row on B2.
  nextPick = "tableDeleteRow";
  await rightClick(b2);
  expect(requests).toHaveLength(2);
  expect(requests[1]!.items.map((item) => item.id)).toContain("tableAddRowAbove");
  expect(requests[1]!.items.map((item) => item.id)).toContain("tableDeleteRow");
  expect(requests[1]!.items.map((item) => item.id)).toContain("tableDeleteTable");
  expect(field().value().trim()).toBe("Intro\n\n| H1 | H2 |\n| -- | -- |\n| A1 | A2 |");
}, 15_000);

test("Cmd-A twice then Backspace deletes the whole table in the composer", async () => {
  const { field } = await mountComposer("| H1 | H2 |\n| --- | --- |\n| A1 | A2 |");
  const a1 = [...host.querySelectorAll("td")].find((el) => el.textContent === "A1")!;
  const pm = host.querySelector<HTMLElement>(".ProseMirror")!;

  // Focus A1 via tableCapabilities target selection, then Cmd-A twice + Backspace.
  act(() => {
    field().tableCapabilities({ target: a1, clientX: 0, clientY: 0, buttons: 2 });
    pm.dispatchEvent(new KeyboardEvent("keydown", { key: "a", metaKey: true, bubbles: true, cancelable: true }));
    pm.dispatchEvent(new KeyboardEvent("keydown", { key: "a", metaKey: true, bubbles: true, cancelable: true }));
    pm.dispatchEvent(new KeyboardEvent("keydown", { key: "Backspace", bubbles: true, cancelable: true }));
  });
  await settle();
  expect(field().value().trim()).toBe("");
  expect(host.querySelector("table")).toBeNull();
}, 15_000);
