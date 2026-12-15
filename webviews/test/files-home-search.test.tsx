// Files Home's search (#75699): typing lists the matching files and folders under the field, the
// field's arrows move the highlighted match (FilesPage owns `searchIndex`), and a press picks one. The
// list is ui/DrivenList and its rows DrivenRow options. The tests named "Files Home search..." hold
// what the list did when #75699 drew it by hand (they pass on that version too); the others hold what
// the driven list adds: a press leaves the keyboard in the field, and Return on a row picks it.
import { afterEach, expect, test } from "bun:test";
import { act, createRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";
import type { SearchHit } from "../src/pages/files/store";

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
  "customElements",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

const HITS: SearchHit[] = [
  { path: "src/main.ts", name: "main.ts", folder: "src", kind: "file" },
  { path: "src/components", name: "components", folder: "src", kind: "directory" },
  { path: "README.md", name: "README.md", folder: "", kind: "file" },
];

async function render(picked: string[], query: string, searchIndex: number, hits: readonly SearchHit[] = HITS) {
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
    // The file icons' sprite comes from @pierre/trees, which registers its element on import.
    customElements: win.customElements,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(Date.now()), 0),
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const { FilesHome } = await import("../src/pages/files/FilesHome");
  const field = createRef<HTMLInputElement>();
  root = createRoot(win.document.getElementById("root")!);
  act(() =>
    root!.render(
      <FilesHome
        searchInputRef={field}
        searchQuery={query}
        searchIndex={searchIndex}
        searchHits={hits}
        sidebarOpen
        recents={[]}
        onSearchFocus={() => {}}
        onSearchChange={() => {}}
        onSearchKeyDown={() => {}}
        onPickHit={(hit) => void picked.push(hit.path)}
        onBrowseFiles={() => {}}
        onNewFile={() => {}}
        onChooseFolder={() => {}}
        onOpenRecent={() => {}}
      />,
    ),
  );
  return { doc: win.document, field };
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

/** A whole mouse click: press, release, click; whether the page let the press go (not prevented). */
function click(target: Element): boolean {
  const View = dom!.window;
  const down = new View.MouseEvent("pointerdown", { bubbles: true, cancelable: true, button: 0, buttons: 1 });
  Object.defineProperties(down, { pointerId: { value: 1 }, pointerType: { value: "mouse" } });
  let pressed = true;
  act(() => {
    pressed = target.dispatchEvent(down);
    target.dispatchEvent(new View.MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
    target.dispatchEvent(new View.MouseEvent("mouseup", { bubbles: true, cancelable: true, button: 0 }));
    target.dispatchEvent(new View.MouseEvent("click", { bubbles: true, cancelable: true, button: 0, detail: 1 }));
  });
  return pressed;
}

const list = (doc: Document) => doc.querySelector<HTMLElement>('[role="listbox"]');
const options = (doc: Document) => [...doc.querySelectorAll<HTMLElement>('[role="listbox"] [role="option"]')];
const describe = (doc: Document) =>
  options(doc).map(
    (option) =>
      `${[...option.querySelectorAll("span")]
        .map((part) => part.textContent)
        .filter(Boolean)
        .join(" ")}` +
      `${option.getAttribute("aria-selected") === "true" ? " [selected]" : ""}` +
      `${option.classList.contains("is-active") ? " [active]" : ""}`,
  );

test("Files Home search: no query shows no list; a query lists its matches with their folders, the field's match selected", async () => {
  const { doc } = await render([], "", 0);
  expect(list(doc)).toBeNull();
  await act(async () => root!.unmount());
  root = undefined;
  await settleReact();

  const second = await render([], "ma", 1);
  expect(list(second.doc)?.getAttribute("aria-label")).toBe("Matching files and folders");
  expect(describe(second.doc)).toEqual(["main.ts src", "components src [selected] [active]", "README.md"]);
});

test("Files Home search: a press on a match picks it", async () => {
  const picked: string[] = [];
  const { doc } = await render(picked, "ma", 0);
  click(options(doc)[2]!);
  expect(picked).toEqual(["README.md"]);
  click(options(doc)[1]!);
  expect(picked).toEqual(["README.md", "src/components"]);
});

test("Files Home search: a query with no match says so", async () => {
  const { doc } = await render([], "zz", 0, []);
  expect(options(doc)).toEqual([]);
  expect(list(doc)?.textContent).toBe("No matching files or folders");
});

test("the matches (ui/DrivenList) leave the keyboard in the field: a press keeps its focus, Return on a match picks it", async () => {
  const picked: string[] = [];
  const { doc, field } = await render(picked, "ma", 0);
  act(() => field.current!.focus());
  expect(doc.activeElement).toBe(field.current);
  // The press itself is the list's: it does not move focus off the field.
  expect(click(options(doc)[0]!)).toBe(false);
  expect(picked).toEqual(["src/main.ts"]);

  // Tab reaches a match, as a button did; Return or Space on it picks it.
  const row = options(doc)[2]!;
  expect(row.tabIndex).toBe(0);
  act(() => row.focus());
  for (const key of ["Enter", " "])
    act(() => {
      row.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true }));
    });
  expect(picked).toEqual(["src/main.ts", "README.md", "README.md"]);
});
