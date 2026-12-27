// l10n-allow-file: test fixture folder paths and URLs, not shipped UI.
import { afterEach, beforeEach, expect, jest, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { SourcesSection } from "./SourcesSection";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "ResizeObserver",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    ResizeObserver: class {
      observe() {}
      disconnect() {}
    },
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
});

afterEach(async () => {
  jest.useRealTimers();
  act(() => root?.unmount());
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

test("SourcesSection FolderRow deduplicates remove clicks, catches sync throws, and auto-clears failure alerts", async () => {
  jest.useFakeTimers();
  const removed: string[] = [];
  let pendingReject!: (err: Error) => void;
  const onRemoveFolder = (folder: string) => {
    removed.push(folder);
    if (removed.length === 1) {
      return new Promise<void>((_, reject) => {
        pendingReject = reject;
      });
    }
    throw new Error("permission denied");
  };

  act(() =>
    root!.render(
      <SourcesSection
        sources={[]}
        folders={["/workspace/docs"]}
        expanded={false}
        onExpandedChange={() => {}}
        onRemoveFolder={onRemoveFolder}
      />,
    ),
  );
  const removeBtn = () => container.querySelector<HTMLButtonElement>('button[aria-label*="docs"]');
  await act(async () => {
    removeBtn()!.click();
    removeBtn()!.click();
  });
  expect(removed).toEqual(["/workspace/docs"]);

  await act(async () => {
    pendingReject(new Error("busy"));
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(container.querySelector('[role="alert"]')?.textContent).toBe("busy");

  // Failure alert auto-clears after 4s so the folder row and remove button recover.
  await act(async () => {
    jest.advanceTimersByTime(4_000);
  });
  expect(container.querySelector('[role="alert"]')).toBeNull();
  expect(removeBtn()).not.toBeNull();

  // Synchronous throw is caught and displayed cleanly instead of crashing.
  await act(async () => {
    removeBtn()!.click();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(container.querySelector('[role="alert"]')?.textContent).toBe("permission denied");
});

test("SourcesSection SourceRow ignores Alt+click and middle-click on links, and deduplicates async image reads", async () => {
  const openedBeside: string[] = [];
  const openedImages: Array<[string, string]> = [];
  let resolveImage!: (src: string | undefined) => void;
  let reads = 0;

  act(() =>
    root!.render(
      <SourcesSection
        sources={[
          { kind: "url", label: "Example", url: "https://example.com" },
          { kind: "image", label: "shot.png", url: "", image: { id: "img-1" } },
        ]}
        expanded={false}
        onExpandedChange={() => {}}
        onOpenBeside={(url) => openedBeside.push(url)}
        onOpenImage={(src, alt) => openedImages.push([src, alt])}
        readImage={() => {
          reads += 1;
          return new Promise<string | undefined>((resolve) => {
            resolveImage = resolve;
          });
        }}
      />,
    ),
  );

  const link = container.querySelector<HTMLAnchorElement>("a.acpmux-session-info-source__link")!;
  const altClick = new dom!.window.MouseEvent("click", { bubbles: true, cancelable: true, altKey: true, button: 0 });
  const middleClick = new dom!.window.MouseEvent("click", { bubbles: true, cancelable: true, button: 1 });
  act(() => {
    link.dispatchEvent(altClick);
    link.dispatchEvent(middleClick);
  });
  expect(altClick.defaultPrevented).toBe(false);
  expect(openedBeside).toEqual([]);

  const plainClick = new dom!.window.MouseEvent("click", { bubbles: true, cancelable: true, button: 0 });
  act(() => {
    link.dispatchEvent(plainClick);
  });
  expect(plainClick.defaultPrevented).toBe(true);
  expect(openedBeside).toEqual(["https://example.com"]);

  // Same-tick double click on an async image source calls readImage once.
  const imgBtn = container.querySelector<HTMLButtonElement>("button.acpmux-session-info-source__link")!;
  await act(async () => {
    imgBtn.click();
    imgBtn.click();
  });
  expect(reads).toBe(1);

  await act(async () => {
    resolveImage("data:image/png;base64,AA==");
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(openedImages).toEqual([["data:image/png;base64,AA==", "shot.png"]]);
});
