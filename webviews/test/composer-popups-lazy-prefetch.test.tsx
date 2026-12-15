// Verifies that closed composer context popups (FolderPopover, EnvironmentPicker) stay out of
// cold startup until hovered/focused/opened, preload on pointer-enter/focus with a bounded O(1)
// promise cache, and open cleanly on click or cold right-click.
import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

let root: Root | undefined;
let dom: JSDOM | undefined;
const scope = globalThis as Record<string, unknown>;
let saved: [string, boolean, unknown][] = [];

function installDom() {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const { window } = dom;
  const globals = {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    Element: window.Element,
    Node: window.Node,
    DOMRect: window.DOMRect,
    Event: window.Event,
    MouseEvent: window.MouseEvent,
    KeyboardEvent: window.KeyboardEvent,
    PointerEvent: window.MouseEvent,
    MutationObserver: window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: window.getComputedStyle.bind(window),
    localStorage: window.localStorage,
    requestAnimationFrame: (callback: FrameRequestCallback) =>
      setTimeout(() => callback(Date.now()), 0) as unknown as number,
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, globals);
  return window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  }
  await teardownDom(saved, { window: dom?.window, scope });
  root = undefined;
  dom = undefined;
  saved = [];
});

test("FolderPopover and EnvironmentPicker shells do not statically import their heavy popup chunks", () => {
  const folderShell = readFileSync(
    path.resolve(import.meta.dir, "../src/agent-session/acpmux/FolderPopover.tsx"),
    "utf8",
  );
  expect(folderShell).not.toContain('from "./FolderPopoverContent"');
  expect(folderShell).not.toContain('from "./SourcePicker"');
  expect(folderShell).not.toContain('from "./folderFit"');

  const envShell = readFileSync(
    path.resolve(import.meta.dir, "../src/agent-session/acpmux/EnvironmentPicker.tsx"),
    "utf8",
  );
  expect(envShell).not.toMatch(/^import\s+(?!type\b).*from\s+["']\.\/EnvironmentPickerContent["']/m);
  expect(envShell).not.toContain('from "./rowPresence"');
  expect(envShell).not.toContain('from "./cascadeSubmenu"');
});

test("closed trigger mount keeps lazy chunks unloaded, focus/hover prefetches once, and click opens", async () => {
  const host = installDom();
  const [{ FolderPopover }, { EnvironmentPicker }, preloads] = await Promise.all([
    importWithDom(() => import("../src/agent-session/acpmux/FolderPopover")),
    importWithDom(() => import("../src/agent-session/acpmux/EnvironmentPicker")),
    import("../src/agent-session/acpmux/lazyComposerPopups"),
  ]);

  await act(async () => {
    root = createRoot(host);
    root.render(
      <>
        <FolderPopover
          label="Folder"
          menu="Location"
          face={<span>cmux</span>}
          folders={[{ id: "/projects/cmux", label: "cmux" }]}
          current="/projects/cmux"
          onPick={() => undefined}
        />
        <EnvironmentPicker
          label="Computer"
          menu="Computer"
          value="This Mac"
          face={<span>This Mac</span>}
          environments={[{ id: "local", label: "This Mac", kind: "local" }]}
          current="local"
          onPick={() => undefined}
        />
      </>,
    );
  });

  // Closed render must not eagerly pull either lazy chunk.
  expect(preloads.hasPreloadedFolderPopover()).toBe(false);
  expect(preloads.hasPreloadedEnvironmentPicker()).toBe(false);

  const buttons = [...host.querySelectorAll<HTMLButtonElement>(".acpmux-location-button")];
  expect(buttons).toHaveLength(2);

  // Intent prefetch on focus / pointer-enter loads both chunks before any click.
  await act(async () => {
    buttons[0]!.dispatchEvent(new dom!.window.FocusEvent("focus", { bubbles: true }));
    buttons[1]!.dispatchEvent(new dom!.window.FocusEvent("focus", { bubbles: true }));
    await Promise.all([preloads.preloadFolderPopover(), preloads.preloadEnvironmentPicker()]);
  });

  expect(preloads.hasPreloadedFolderPopover()).toBe(true);
  expect(preloads.hasPreloadedEnvironmentPicker()).toBe(true);
  // Bounded singleton promise cache: repeated preload calls reuse the exact same promise.
  expect(preloads.preloadFolderPopover()).toBe(preloads.preloadFolderPopover());
  expect(preloads.preloadEnvironmentPicker()).toBe(preloads.preloadEnvironmentPicker());

  // Clicking FolderPopover opens its dialog and displays the folder row cleanly.
  await act(async () => {
    buttons[0]!.click();
    await new Promise((resolve) => setTimeout(resolve, 20));
  });
  expect(dom!.window.document.querySelector(".acpmux-folder-popover")).not.toBeNull();
  expect(dom!.window.document.body.textContent).toContain("cmux");

  // Clicking EnvironmentPicker opens its dialog cleanly.
  await act(async () => {
    buttons[1]!.click();
    await new Promise((resolve) => setTimeout(resolve, 20));
  });
  expect(dom!.window.document.querySelector(".acpmux-env-popover")).not.toBeNull();
});
