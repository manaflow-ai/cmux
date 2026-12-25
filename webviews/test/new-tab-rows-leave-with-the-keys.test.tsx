// The New Tab page's rows are the keyboard's: the lit row is where Return goes, and the arrows move it.
// Seen: a letter typed in the page's field opened its rows; Cmd-L then gave the keys to the address bar,
// which opened its own list, and the page's rows stayed open under it with their row still lit until
// Return. Two lists, two lit rows.
//
// The page hid its rows at a press outside and at Escape only. It now hides them when its window loses
// the keys too, by the same dismiss: the text stays, and the rows come back at the next edit.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { MarkdownFieldElement } from "../src/agent-session/acpmux/MarkdownField";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { noChat } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));
const { proseMirrorGlobals } = await importWithDom(() => import("../src/agent-session/acpmux/promptFieldTesting"));

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "MutationObserver",
  "getSelection",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;
let host: HTMLElement;
let window: JSDOM["window"];

beforeAll(() => {
  window = new JSDOM("<!doctype html><div id=root></div>").window;
  Object.assign(window, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  Object.assign(scope, {
    ...proseMirrorGlobals(window as unknown as Window & typeof globalThis),
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    // The suggestions' Popover (Base UI and Floating UI) reads these.
    Node: window.Node,
    Element: window.Element,
    getComputedStyle: window.getComputedStyle.bind(window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
  });
  host = window.document.getElementById("root")!;
});

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

const noop = () => {};

async function render() {
  const { createRoot } = await import("react-dom/client");
  const { NewTabScreen } = await import("../src/agent-session/acpmux/newtab/NewTabScreen");
  act(() => root?.unmount());
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <NewTabScreen
        template="cards"
        snapshot={noChat()}
        lastAgent="claude"
        onAsk={noop}
        onOpen={noop}
        onSearch={noop}
        onCreate={noop}
        onShell={noop}
        onJump={noop}
        onOpenSession={noop}
        onShowAll={noop}
      />,
    ),
  );
}

/// The page's field once its editor is there.
async function readyField() {
  const field = host.querySelector<MarkdownFieldElement>(".nt-field")!;
  for (let turn = 0; turn < 200 && !(field.acpmuxMarkdownField && field.querySelector("[contenteditable]")); turn++)
    await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  return field;
}

async function type(text: string) {
  const field = await readyField();
  const handle = field.acpmuxMarkdownField!;
  const editor = field.querySelector<HTMLElement>("[contenteditable]")!;
  await act(async () => {
    handle.writeText(text, text.length, text.length);
    editor.focus();
    handle.setCaret(text.length);
  });
}

/// What the page shows of its rows, by count: the lists open, their rows, the rows lit as Return's.
function shown() {
  const rows = [...window.document.querySelectorAll<HTMLElement>('[role="option"]')];
  return {
    lists: window.document.querySelectorAll("#nt-rows").length,
    rows: rows.length > 0,
    lit: rows.filter((option) => option.getAttribute("aria-selected") === "true").length,
  };
}

const OPEN = { lists: 1, rows: true, lit: 1 };
const CLOSED = { lists: 0, rows: false, lit: 0 };

/// The page's window loses the keys, or gets them back, as when the address bar takes them and returns them.
async function windowKeys(event: "blur" | "focus") {
  await act(async () => void window.dispatchEvent(new window.FocusEvent(event)));
}

test("the rows and their lit row go when the page's window loses the keys, and the text stays", async () => {
  await render();
  await type("helo");
  expect(shown()).toEqual(OPEN);

  await windowKeys("blur");

  expect(shown()).toEqual(CLOSED);
  expect((await readyField()).acpmuxMarkdownField!.plainText()).toBe("helo");
});

test("with the keys back in the page, the rows stay away until the next edit", async () => {
  await render();
  await type("helo");
  await windowKeys("blur");

  await windowKeys("focus");
  expect(shown()).toEqual(CLOSED);

  await type("helo again");
  expect(shown()).toEqual(OPEN);
});

test("a window that loses the keys before anything is typed hides no later rows", async () => {
  await render();
  await readyField();
  await windowKeys("blur");
  await windowKeys("focus");

  await type("helo");

  expect(shown()).toEqual(OPEN);
});
