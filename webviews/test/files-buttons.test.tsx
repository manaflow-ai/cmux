// The Files page's buttons (#75699) through the page and its mock host: a folder row's New File and New
// Folder; Files Home's Browse Files, New File and recent files; an image's zoom pill; a binary file's Open
// in Tab; the notice's Dismiss. They are ui/Button, and a folder row's names ui/Tooltip. The tests named
// "Files buttons..." hold what each did when #75699 drew them as raw buttons with title attributes (they
// pass on that version too); the last two hold the tooltips that replace the titles and their layer.
// The sidebar header (Refresh, New File, New Folder, the root's folder menu) and Home's Open Folder are
// #76369's own raw buttons, not converted here; the first test holds the header's behavior all the same.
import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";
import { actTurn, until } from "./support/until";
import { installVirtualSizes } from "./support/virtualSizes";
import type { FilesStore } from "../src/pages/files/store";
import type { MockFilesProvider } from "../src/pages/files/mockProvider";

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
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

const IMAGE = "data:image/png;base64,iVBORw0KGgo=";

async function render(): Promise<{ doc: Document; store: FilesStore; provider: MockFilesProvider; ops: string[] }> {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  for (const key of KEYS) saved.set(key, scope[key]);
  const win = dom.window;
  win.HTMLElement.prototype.scrollIntoView = () => {};
  // The tree is windowed: give it a viewport and its rows a height, as a browser would.
  installVirtualSizes(win, (element) => (element.classList.contains("fv-tree") ? 600 : 29));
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
    localStorage: win.localStorage,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(Date.now()), 0),
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const { FilesPage } = await import("../src/pages/files/FilesPage");
  const { FilesStore } = await import("../src/pages/files/store");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const { FilesOps } = await import("../src/pages/files/types");
  const { createStrings } = await import("../src/pages/shared/i18n");
  const { TooltipProvider } = await import("../src/ui/Tooltip");
  const table = (await import("../src/pages/files/generated/strings.json")).default;

  // The sample folder, an image and a binary file; the host's ops are recorded.
  const provider = new MockFilesProvider({ ...structuredClone(sampleTree), "logo.png": null, "data.bin": null });
  const ops: string[] = [];
  const call = provider.call.bind(provider);
  provider.call = async <R,>(op: string, params: unknown): Promise<R> => {
    ops.push(op);
    const path = String((params as { path?: unknown } | undefined)?.path ?? "");
    const read = op === FilesOps.read && (path === "logo.png" || path === "data.bin");
    if (!read) return call<R>(op, params);
    const image = path === "logo.png";
    return {
      path,
      name: path,
      text: "",
      hash: `mock-${path}`,
      size: 2048,
      binary: true,
      readOnly: true,
      ...(image ? { dataUrl: IMAGE } : {}),
    } as R;
  };
  const store = new FilesStore(provider);
  root = createRoot(win.document.getElementById("root")!);
  // As main.tsx mounts it.
  act(() =>
    root!.render(
      <TooltipProvider>
        <FilesPage store={store} strings={createStrings(table)} />
      </TooltipProvider>,
    ),
  );
  await act(() => store.start());
  return { doc: win.document, store, provider, ops };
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

/** Lets the host's answers land: a few macrotasks inside act. */
const settle = () =>
  act(async () => {
    for (let i = 0; i < 4; i++) await new Promise((resolve) => setTimeout(resolve, 0));
  });

async function click(target: Element) {
  const View = dom!.window;
  await act(async () => {
    target.dispatchEvent(new View.MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
    target.dispatchEvent(new View.MouseEvent("mouseup", { bubbles: true, cancelable: true, button: 0 }));
    target.dispatchEvent(new View.MouseEvent("click", { bubbles: true, cancelable: true, button: 0, detail: 1 }));
  });
  await settle();
}

const button = (doc: Document, name: string) => {
  const found = [...doc.querySelectorAll<HTMLButtonElement>("button")].find(
    (node) => node.getAttribute("aria-label") === name || node.textContent?.trim() === name,
  );
  if (!found) throw new Error(`no button ${name}`);
  return found;
};
const creator = (doc: Document) => doc.querySelector<HTMLInputElement>(".fv-tree input");
const treeRow = (doc: Document, name: string) =>
  [...doc.querySelectorAll<HTMLElement>('[role="treeitem"]')].find((row) => row.textContent?.startsWith(name))!;

test("Files buttons: the sidebar header refreshes the folder and starts a new file or folder at its root", async () => {
  const { doc, ops } = await render();
  expect(doc.querySelector(".fv-sb-root")?.textContent).toBe("app");
  for (const name of ["Refresh files", "New file", "New folder"]) {
    expect(button(doc, name).getAttribute("type")).toBe("button");
    expect(button(doc, name).classList.contains("fv-sb-btn")).toBe(true);
  }

  const before = ops.length;
  await click(button(doc, "Refresh files"));
  expect(ops.slice(before)).toContain("cmux.files.list");

  expect(creator(doc)).toBeNull();
  await click(button(doc, "New file"));
  expect(creator(doc)?.placeholder).toBe("new-file.txt");
  await act(async () => {
    creator(doc)!.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  await settle();
  expect(creator(doc)).toBeNull();
  await click(button(doc, "New folder"));
  expect(creator(doc)?.placeholder).toBe("folder-name");
});

test("Files buttons: a folder row's New File starts a file in that folder without toggling the row", async () => {
  const { doc } = await render();
  const src = treeRow(doc, "src");
  expect(src.getAttribute("aria-expanded")).toBe("false");
  const newFile = button(doc, "New file in src");
  expect(newFile.getAttribute("type")).toBe("button");
  expect(button(doc, "New folder in src").getAttribute("type")).toBe("button");
  await click(newFile);
  // The press opens the folder for its new row and starts it there; the row's own click (a toggle)
  // does not run as well, or the folder would close again.
  expect(treeRow(doc, "src").getAttribute("aria-expanded")).toBe("true");
  expect(creator(doc)?.placeholder).toBe("new-file.txt");
});

test("Files buttons: Files Home's Browse Files, New File and a recent file do what they say", async () => {
  const { doc, store } = await render();
  expect([...doc.querySelectorAll(".fv-home-actions button")].map((node) => node.textContent)).toEqual([
    "New File",
    "Open Folder…",
  ]);
  await click(button(doc, "New File"));
  expect(creator(doc)?.placeholder).toBe("new-file.txt");

  // With the sidebar hidden, Browse Files shows it again.
  await click(button(doc, "Hide file sidebar"));
  expect(doc.querySelector(".fv-sidebar")).toBeNull();
  await click(button(doc, "Browse Files"));
  expect(doc.querySelector(".fv-sidebar")).not.toBeNull();

  // A file once opened is a recent file on Home; a press opens it again.
  await act(async () => store.openFile("src/main.ts"));
  await settle();
  await act(async () => store.goHome());
  await settle();
  const recent = [...doc.querySelectorAll<HTMLButtonElement>(".fv-home-recents button")];
  expect(recent.map((node) => node.querySelector(".fv-home-row-label")?.textContent)).toEqual(["main.ts"]);
  expect(recent[0]!.getAttribute("type")).toBe("button");
  await click(recent[0]!);
  expect(store.getSnapshot().activeFile?.path).toBe("src/main.ts");
});

test("Files buttons: an image's pill zooms in, out and back to fit; a binary file opens in its own tab", async () => {
  const { doc, store, provider } = await render();
  await act(async () => store.openFile("logo.png"));
  await settle();
  const fit = () => doc.querySelector(".fv-image-pill-fit")?.textContent;
  const scale = () => doc.querySelector<HTMLImageElement>(".fv-image-img")?.style.transform;
  expect(fit()).toBe("Fit (100%)");
  await click(button(doc, "Zoom in"));
  await click(button(doc, "Zoom in"));
  expect(fit()).toBe("150%");
  expect(scale()).toBe("scale(1.5)");
  await click(button(doc, "Zoom out"));
  expect(fit()).toBe("125%");
  await click(doc.querySelector(".fv-image-pill-fit")!);
  expect(fit()).toBe("Fit (100%)");
  for (const node of doc.querySelectorAll(".fv-image-pill button")) expect(node.getAttribute("type")).toBe("button");

  await act(async () => store.openFile("data.bin"));
  await settle();
  await click(button(doc, "Open in Tab"));
  expect(provider.opened).toEqual(["data.bin"]);
});

test("Files buttons: the notice's Dismiss clears it", async () => {
  const { doc, store } = await render();
  await act(async () => store.showNotice("New Folder is not available yet."));
  expect(doc.querySelector(".fv-notice-bar span")?.textContent).toBe("New Folder is not available yet.");
  await click(button(doc, "Dismiss"));
  expect(doc.querySelector(".fv-notice-bar")).toBeNull();
});

test("the sidebar's names are ui/Tooltip, not title attributes: each shows on hover after the app's delay", async () => {
  const { doc } = await render();
  // No title is left in the sidebar: its header (#76369's folder switcher too) and every row.
  expect(doc.querySelectorAll(".fv-sb-head [title], .fv-row-actions [title]").length).toBe(0);
  const shownTip = () => doc.querySelector('[role="tooltip"][data-open]');
  const hover = async (target: Element) => {
    for (const type of ["pointerover", "pointerenter", "mouseover", "mouseenter", "mousemove"]) {
      const event = new dom!.window.MouseEvent(type, { bubbles: !type.endsWith("enter"), cancelable: true });
      Object.defineProperty(event, "pointerType", { value: "mouse" });
      act(() => {
        target.dispatchEvent(event);
      });
    }
    // It shows after the app's hover delay (ui/hoverIntent.ts tooltipDelay): wait for it, not the clock.
    await until(() => shownTip() !== null, actTurn);
    const shown = shownTip()?.textContent;
    for (const type of ["pointerout", "pointerleave", "mouseout", "mouseleave"]) {
      act(() => {
        target.dispatchEvent(new dom!.window.MouseEvent(type, { bubbles: !type.endsWith("leave"), cancelable: true }));
      });
    }
    await until(() => shownTip() === null, actTurn);
    return shown;
  };
  expect(await hover(button(doc, "New file in src"))).toBe("New File");
  expect(await hover(button(doc, "New folder in src"))).toBe("New Folder");
  expect(await hover(button(doc, "Refresh files"))).toBe("Refresh");
  expect(await hover(button(doc, "New file"))).toBe("New File");
  expect(await hover(button(doc, "New folder"))).toBe("New Folder");
  const root = doc.querySelector(".fv-sb-root-btn")!;
  expect(root.tagName).toBe("BUTTON");
  expect(await hover(root)).toMatch(/ - Click to switch folder, or drag onto a pane$/);
});

test("Files buttons: the sidebar's folder name opens the folder switcher, whose Choose Folder… closes it", async () => {
  const { doc } = await render();
  const root = doc.querySelector<HTMLButtonElement>(".fv-sb-root-btn")!;
  expect(root.getAttribute("type")).toBe("button");
  expect(root.getAttribute("aria-expanded")).toBe("false");
  await click(root);
  expect(root.getAttribute("aria-expanded")).toBe("true");
  const choose = button(doc, "Choose Folder…");
  expect(choose.classList.contains("fv-menu-item")).toBe(true);
  expect(doc.querySelectorAll(".fv-folder-menu [title]").length).toBe(0);
  await click(choose);
  expect(doc.querySelector(".fv-folder-menu")).toBeNull();
  expect(root.getAttribute("aria-expanded")).toBe("false");
});

test("the page's tooltips sit on the tooltip layer, as the title tooltips did, above the sidebar's resize edge", () => {
  // The page loads no ui.css, so nothing else layers a ui/Tooltip's positioner here.
  const css = readFileSync(new URL("../src/pages/files/styles.css", import.meta.url), "utf8");
  const rule =
    /html\[data-cmux-page="files"\] \.ui-positioner:has\(> \.ui-tooltip\) \{\s*z-index: var\(--layer-tooltip\);\s*\}/;
  expect(css).toMatch(rule);
});
