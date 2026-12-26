// The Files page's toolbar (#75699): Back and Forward, the file's name with its path on hover, the
// Save chip, the Markdown Preview | Source toggle, the More menu (Save, Word Wrap and Minimap checks or
// the reading settings, the file's actions; New File and Refresh Files with no file open), quick open
// and the sidebar toggle. More is ui/Menu, the toggle ui/Tabs, the quick-open list ui/DrivenList and the
// buttons ui/Button. The tests named "the toolbar..." hold what the toolbar did when #75699 drew these
// by hand (they pass on that version too); the others hold the keys and tooltip the ui/ parts add.
import { afterEach, expect, test } from "bun:test";
import { act, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";
import { until } from "./support/until";
import type { ReadingPrefs } from "../src/pages/files/MarkdownFilePane";
import type { ActiveFileState } from "../src/pages/files/store";
import type { MarkdownViewMode } from "../src/pages/files/types";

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

type Ran = string[];

function file(path: string, extra: Partial<ActiveFileState> = {}): ActiveFileState {
  return {
    path,
    name: path.slice(path.lastIndexOf("/") + 1),
    text: "",
    savedText: "",
    hash: "h",
    navSeq: 1,
    loadSeq: 1,
    size: 10,
    binary: false,
    readOnly: false,
    loading: false,
    saving: false,
    dirty: false,
    ...extra,
  };
}

async function render(ran: Ran, active: ActiveFileState | null, start: { mdMode?: MarkdownViewMode } = {}) {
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
  const { FilesToolbar } = await import("../src/pages/files/FilesToolbar");

  // The page's state for the toolbar, as FilesPage keeps it: a pick or a toggle redraws it.
  function Page() {
    const [wordWrap, setWordWrap] = useState(false);
    const [minimap, setMinimap] = useState(true);
    const [reading, setReading] = useState<ReadingPrefs>({ font: "sans", size: 15, width: "68ch" });
    const [mdMode, setMdMode] = useState<MarkdownViewMode>(start.mdMode ?? "preview");
    const [quickOpen, setQuickOpen] = useState(false);
    const [sidebarOpen, setSidebarOpen] = useState(true);
    const log = (name: string) => () => void ran.push(name);
    return (
      <FilesToolbar
        activeFile={active}
        canGoBack
        canGoForward={false}
        mdMode={mdMode}
        wordWrap={wordWrap}
        minimap={minimap}
        reading={reading}
        sidebarOpen={sidebarOpen}
        quickOpen={quickOpen}
        searchQuery=""
        searchIndex={0}
        searchHits={[]}
        recents={["src/main.ts", "docs/guide.md"]}
        onGoBack={log("back")}
        onGoForward={log("forward")}
        onGoHome={log("home")}
        onSave={log("save")}
        onSetMdMode={(mode) => {
          ran.push(`mode:${mode}`);
          setMdMode(mode);
        }}
        onToggleWordWrap={() => {
          ran.push("wordWrap");
          setWordWrap((on) => !on);
        }}
        onToggleMinimap={() => {
          ran.push("minimap");
          setMinimap((on) => !on);
        }}
        onChangeReading={(next) => {
          ran.push(`reading:${next.font}:${next.size}`);
          setReading(next);
        }}
        onOpenInTab={log("openInTab")}
        onCopyRelative={log("copyRelative")}
        onCopyFull={log("copyFull")}
        onNewFile={log("newFile")}
        onRefresh={log("refresh")}
        onToggleQuickOpen={() => {
          ran.push("quickOpen");
          setQuickOpen((open) => !open);
        }}
        onCloseQuickOpen={() => setQuickOpen(false)}
        onFocusHomeSearch={log("homeSearch")}
        onSearchChange={() => {}}
        onSearchKeyDown={() => {}}
        onPickHit={(hit) => void ran.push(`hit:${hit.path}`)}
        onOpenRecent={(path) => void ran.push(`recent:${path}`)}
        onToggleSidebar={() => {
          ran.push("sidebar");
          setSidebarOpen((open) => !open);
        }}
      />
    );
  }

  root = createRoot(win.document.getElementById("root")!);
  act(() => root!.render(<Page />));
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
  const event = new dom!.window.MouseEvent(type, {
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
  [...doc.querySelectorAll<HTMLButtonElement>("button")].find(
    (node) => node.getAttribute("aria-label") === name || node.textContent?.trim() === name,
  )!;
const more = (doc: Document) => button(doc, "More options");
const menu = (doc: Document) => doc.querySelector<HTMLElement>('[role="menu"]');
/** The open menu's rows, a checkbox row with its check: "Word Wrap", "Minimap ✓". */
const rows = (doc: Document) =>
  [...(menu(doc)?.querySelectorAll<HTMLElement>('[role="menuitem"], [role="menuitemcheckbox"]') ?? [])].map((row) =>
    [...row.querySelectorAll("span")]
      .map((part) => part.textContent?.trim())
      .filter(Boolean)
      .join(" "),
  );
const row = (doc: Document, name: string) =>
  [...doc.querySelectorAll<HTMLElement>('[role="menuitem"], [role="menuitemcheckbox"]')].find((node) =>
    node.textContent?.trim().startsWith(name),
  )!;
const checked = (doc: Document) =>
  [...doc.querySelectorAll<HTMLElement>('[role="menuitemcheckbox"]')].map(
    (node) => `${node.textContent?.replace("✓", "").trim()}=${node.getAttribute("aria-checked")}`,
  );
const readingButtons = (doc: Document) =>
  [...(menu(doc)?.querySelectorAll<HTMLButtonElement>(".fv-rs-row button") ?? [])].map(
    (node) => `${node.textContent}${node.classList.contains("is-active") ? "*" : ""}`,
  );
const highlighted = (doc: Document) =>
  doc.querySelector<HTMLElement>('[role="menuitem"][data-highlighted], [role="menuitemcheckbox"][data-highlighted]')
    ?.textContent;

test("the toolbar: Back, Forward, the file's name, Save and the sidebar toggle are buttons that do what they say", async () => {
  const ran: Ran = [];
  const doc = await render(ran, file("src/main.ts", { dirty: true }));
  for (const name of ["Back", "Forward", "More options", "Search files", "Hide file sidebar", "Save"])
    expect(button(doc, name).getAttribute("type")).toBe("button");
  expect(button(doc, "Back").disabled).toBe(false);
  expect(button(doc, "Forward").disabled).toBe(true);
  // The title is the breadcrumb: the folder, a separator and the file's name.
  expect(doc.querySelector(".fv-tb-crumb-file")?.textContent).toBe("main.ts");
  expect(doc.querySelector(".fv-tb-title")?.textContent).toBe("src›main.ts");
  // A source file has no Preview | Source toggle.
  expect(doc.querySelector('[role="tablist"]')).toBeNull();
  expect(button(doc, "Hide file sidebar").getAttribute("aria-pressed")).toBe("true");

  await click(button(doc, "Back"));
  await click(button(doc, "Save"));
  await click(button(doc, "Hide file sidebar"));
  expect(ran).toEqual(["back", "save", "sidebar"]);
  expect(button(doc, "Show file sidebar").getAttribute("aria-pressed")).toBe("false");
});

test("the toolbar: More with no file open lists New File and Refresh Files; a pick runs it and closes the menu", async () => {
  const ran: Ran = [];
  const doc = await render(ran, null);
  expect(more(doc).getAttribute("aria-expanded")).toBe("false");
  await click(more(doc));
  expect(more(doc).getAttribute("aria-expanded")).toBe("true");
  expect(more(doc).classList.contains("is-active")).toBe(true);
  expect(rows(doc)).toEqual(["New File", "Refresh Files"]);
  await click(row(doc, "New File"));
  expect(ran).toEqual(["newFile"]);
  expect(menu(doc)).toBeNull();
  expect(more(doc).getAttribute("aria-expanded")).toBe("false");
  expect(more(doc).classList.contains("is-active")).toBe(false);

  await click(more(doc));
  await click(row(doc, "Refresh Files"));
  expect(ran).toEqual(["newFile", "refresh"]);
  expect(menu(doc)).toBeNull();
});

test("the toolbar: More over a changed source file lists Save, the Word Wrap and Minimap checks and the file's actions", async () => {
  const ran: Ran = [];
  const doc = await render(ran, file("src/main.ts", { dirty: true }));
  await click(more(doc));
  expect(rows(doc)).toEqual([
    "Save ⌘S",
    "Word Wrap",
    "Minimap ✓",
    "Open in Own Tab",
    "Copy Relative Path",
    "Copy Full Path",
    "Back to Files Home",
  ]);
  expect(checked(doc)).toEqual(["Word Wrap=false", "Minimap=true"]);

  // A check flips and the menu stays open, its check moving with it.
  await click(row(doc, "Word Wrap"));
  expect(ran).toEqual(["wordWrap"]);
  expect(menu(doc)).not.toBeNull();
  expect(checked(doc)).toEqual(["Word Wrap=true", "Minimap=true"]);
  expect(rows(doc).slice(1, 3)).toEqual(["Word Wrap ✓", "Minimap ✓"]);
  await click(row(doc, "Minimap"));
  expect(ran).toEqual(["wordWrap", "minimap"]);
  expect(checked(doc)).toEqual(["Word Wrap=true", "Minimap=false"]);
  expect(rows(doc).slice(1, 3)).toEqual(["Word Wrap ✓", "Minimap"]);

  // An action runs and closes the menu.
  for (const [name, action] of [
    ["Save", "save"],
    ["Open in Own Tab", "openInTab"],
    ["Copy Relative Path", "copyRelative"],
    ["Copy Full Path", "copyFull"],
    ["Back to Files Home", "home"],
  ] as const) {
    if (!menu(doc)) await click(more(doc));
    await click(row(doc, name));
    expect(ran.at(-1)).toBe(action);
    expect(menu(doc)).toBeNull();
  }
});

test("the toolbar: More over a Markdown preview shows the reading settings; a press changes them and keeps the menu open", async () => {
  const ran: Ran = [];
  const doc = await render(ran, file("docs/guide.md"), { mdMode: "preview" });
  await click(more(doc));
  expect(rows(doc)).toEqual(["Open in Own Tab", "Copy Relative Path", "Copy Full Path", "Back to Files Home"]);
  expect(checked(doc)).toEqual([]);
  expect(readingButtons(doc)).toEqual(["Sans*", "Serif", "Mono", "14px", "15px*", "17px"]);
  for (const node of menu(doc)!.querySelectorAll(".fv-rs-row button")) expect(node.getAttribute("type")).toBe("button");

  await click(button(doc, "Serif"));
  expect(ran).toEqual(["reading:serif:15"]);
  expect(menu(doc)).not.toBeNull();
  await click(button(doc, "17px"));
  expect(ran).toEqual(["reading:serif:15", "reading:serif:17"]);
  expect(readingButtons(doc)).toEqual(["Sans", "Serif*", "Mono", "14px", "15px", "17px*"]);
  expect(menu(doc)).not.toBeNull();
});

test("the toolbar: Escape, a second press on More and a press outside close the menu without running anything", async () => {
  const ran: Ran = [];
  const doc = await render(ran, file("src/main.ts"));
  await click(more(doc));
  expect(menu(doc)).not.toBeNull();
  await key(doc, "Escape");
  expect(menu(doc)).toBeNull();
  expect(more(doc).getAttribute("aria-expanded")).toBe("false");

  await click(more(doc));
  expect(menu(doc)).not.toBeNull();
  await click(more(doc));
  expect(menu(doc)).toBeNull();

  await click(more(doc));
  expect(menu(doc)).not.toBeNull();
  await click(doc.querySelector(".fv-tb-title")!);
  expect(menu(doc)).toBeNull();
  expect(ran).toEqual([]);
});

test("the toolbar: Preview and Source are the Markdown view's tabs; a press picks the mode", async () => {
  const ran: Ran = [];
  const doc = await render(ran, file("docs/guide.md"), { mdMode: "preview" });
  const list = doc.querySelector('[role="tablist"]')!;
  expect(list.getAttribute("aria-label")).toBe("Markdown view");
  const tabs = () =>
    [...list.querySelectorAll('[role="tab"]')].map(
      (tab) =>
        `${tab.textContent?.trim()}:${tab.getAttribute("aria-selected")}${tab.classList.contains("is-active") ? "*" : ""}`,
    );
  expect(tabs()).toEqual(["Preview:true*", "Source:false"]);
  await click(button(doc, "Source"));
  expect(ran).toEqual(["mode:source"]);
  expect(tabs()).toEqual(["Preview:false", "Source:true*"]);
  await click(button(doc, "Preview"));
  expect(ran).toEqual(["mode:source", "mode:preview"]);
  expect(tabs()).toEqual(["Preview:true*", "Source:false"]);
});

test("the toolbar: quick open lists the recent files as options; a press opens one and closes quick open", async () => {
  const ran: Ran = [];
  const doc = await render(ran, file("src/main.ts"));
  expect(doc.querySelector('[role="listbox"]')).toBeNull();
  await click(button(doc, "Search files"));
  expect(ran).toEqual(["quickOpen"]);
  const list = doc.querySelector('[role="listbox"]')!;
  expect(list.getAttribute("aria-label")).toBe("Quick open matches");
  const options = [...list.querySelectorAll<HTMLElement>('[role="option"]')];
  expect(options.map((option) => option.textContent)).toEqual(["main.ts", "guide.md"]);
  expect(options.map((option) => option.getAttribute("aria-selected"))).toEqual(["false", "false"]);
  await click(options[1]!);
  expect(ran).toEqual(["quickOpen", "recent:docs/guide.md"]);
  expect(doc.querySelector('[role="listbox"]')).toBeNull();
});

test("More's menu (ui/Menu) is a menu button whose rows take the arrow keys; Return runs the highlighted row", async () => {
  const ran: Ran = [];
  const doc = await render(ran, null);
  expect(more(doc).getAttribute("aria-haspopup")).toBe("menu");
  await click(more(doc));
  const order = ["New File", "Refresh Files"];
  await key(doc, "ArrowDown");
  const first = order.indexOf(highlighted(doc) ?? "");
  expect(first).toBeGreaterThanOrEqual(0);
  await key(doc, first === 0 ? "ArrowDown" : "ArrowUp");
  const next = order.indexOf(highlighted(doc) ?? "");
  expect(Math.abs(next - first)).toBe(1);
  await key(doc, "Enter");
  expect(ran).toEqual([next === 0 ? "newFile" : "refresh"]);
  expect(menu(doc)).toBeNull();
});

test("the Markdown view's tabs (ui/Tabs) take the arrow keys; only the focused tab is in the tab order", async () => {
  const ran: Ran = [];
  const doc = await render(ran, file("docs/guide.md"), { mdMode: "preview" });
  const tabs = [...doc.querySelectorAll<HTMLElement>('[role="tab"]')];
  expect(tabs.map((tab) => tab.tabIndex)).toEqual([0, -1]);
  act(() => tabs[0]!.focus());
  await key(doc, "ArrowRight");
  expect(doc.activeElement).toBe(tabs[1]!);
  expect(tabs.map((tab) => tab.tabIndex)).toEqual([-1, 0]);
  // An arrow moves focus only; Space picks the focused tab (Return is the browser's own button
  // activation, which jsdom does not synthesize).
  expect(ran).toEqual([]);
  await key(doc, " ");
  expect(ran).toEqual(["mode:source"]);
  expect(tabs.map((tab) => tab.getAttribute("aria-selected"))).toEqual(["false", "true"]);
});

test("the file's path shows in a ui/Tooltip over its name, not a title attribute", async () => {
  const ran: Ran = [];
  const doc = await render(ran, file("src/main.ts"));
  const title = doc.querySelector<HTMLElement>(".fv-tb-title")!;
  expect(title.hasAttribute("title")).toBe(false);
  for (const type of ["pointerover", "pointerenter", "mouseover", "mouseenter", "mousemove"]) {
    const event = new dom!.window.MouseEvent(type, { bubbles: !type.endsWith("enter"), cancelable: true });
    Object.defineProperty(event, "pointerType", { value: "mouse" });
    act(() => {
      title.dispatchEvent(event);
    });
  }
  // It shows after the app's hover delay (ui/hoverIntent.ts tooltipDelay): wait for it, not the clock.
  await until(() => doc.querySelector('[role="tooltip"]') !== null, tick);
  expect(doc.querySelector('[role="tooltip"]')?.textContent).toBe("src/main.ts");
});
