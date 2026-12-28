// l10n-allow-file: test fixture image metadata, not shipped UI.
import { afterAll, afterEach, expect, jest, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { ImageViewer } from "./ImageViewer";
import { COPIED_MS } from "./copyButtonModel";

const frames = {
  requestAnimationFrame: globalThis.requestAnimationFrame,
  cancelAnimationFrame: globalThis.cancelAnimationFrame,
};
installFrames();
afterAll(async () => {
  const globals = globalThis as Record<string, unknown>;
  await settleReact();
  for (const [key, value] of Object.entries(frames)) {
    if (value === undefined) delete globals[key];
    else globals[key] = value;
  }
});

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const GLOBALS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "ClipboardItem",
  "Image",
  "getComputedStyle",
  "IS_REACT_ACT_ENVIRONMENT",
];

function installFrames() {
  const globals = globalThis as Record<string, unknown>;
  globals.requestAnimationFrame ??= (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0);
  globals.cancelAnimationFrame ??= (id: number) => clearTimeout(id);
}

afterEach(async () => {
  jest.useRealTimers();
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

function setupDom(): Document {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of GLOBALS) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    ClipboardItem: class {
      constructor(public items: Record<string, unknown>) {}
    },
    Image: dom.window.Image,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(dom.window.document.getElementById("root")!);
  return dom.window.document;
}

function findButton(document: Document, label: string): HTMLButtonElement | undefined {
  return Array.from(document.querySelectorAll("button")).find((b) => b.getAttribute("aria-label") === label);
}

test("ImageViewer drops out-of-order copy completions and expires prior Copied timer while a newer copy is pending", async () => {
  jest.useFakeTimers();
  const document = setupDom();
  const pending: Array<{ resolve: () => void; reject: (err: Error) => void }> = [];
  Object.defineProperty(document.defaultView!.navigator, "clipboard", {
    configurable: true,
    value: {
      write: () =>
        new Promise<void>((resolve, reject) => {
          pending.push({ resolve, reject });
        }),
    },
  });
  const images = [{ src: "data:image/png;base64,AA==", alt: "Shot" }];
  act(() => root!.render(<ImageViewer images={images} index={0} onIndex={() => {}} onClose={() => {}} />));

  // Click #1 (slow, will fail) then #2 (fast, succeeds).
  await act(async () => {
    findButton(document, "Copy image")!.click();
  });
  await act(async () => {
    findButton(document, "Copy image")!.click();
  });
  expect(pending.length).toBe(2);

  await act(async () => {
    pending[1]!.resolve();
    await Promise.resolve();
  });
  expect(findButton(document, "Copied")).toBeDefined();

  // Late failure from #1 must not overwrite #2's Copied feedback.
  await act(async () => {
    pending[0]!.reject(new Error("stale"));
    await Promise.resolve();
  });
  expect(findButton(document, "Copied")).toBeDefined();

  // Start #3 (still pending) midway through #2's timer: #2's timer must still expire at COPIED_MS.
  await act(async () => {
    jest.advanceTimersByTime(COPIED_MS / 2);
  });
  await act(async () => {
    findButton(document, "Copied")!.click();
  });
  expect(pending.length).toBe(3);

  await act(async () => {
    jest.advanceTimersByTime(COPIED_MS / 2);
  });
  expect(findButton(document, "Copy image")).toBeDefined();

  // Settling #3 now shows its own failure.
  await act(async () => {
    pending[2]!.reject(new Error("failed"));
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(findButton(document, "Couldn’t copy image")).toBeDefined();
});

test("ImageViewer invalidates in-flight copy and image actions after switching away and back", async () => {
  const document = setupDom();
  const pendingCopies: Array<{ resolve: () => void; reject: (err: Error) => void }> = [];
  Object.defineProperty(document.defaultView!.navigator, "clipboard", {
    configurable: true,
    value: {
      write: () =>
        new Promise<void>((resolve, reject) => {
          pendingCopies.push({ resolve, reject });
        }),
    },
  });
  const pendingHost: Array<{ resolve: (reply: unknown) => void }> = [];
  (document.defaultView as unknown as { webkit: unknown }).webkit = {
    messageHandlers: {
      agentSession: {
        postMessage() {
          return new Promise((resolve) => {
            pendingHost.push({ resolve });
          });
        },
      },
    },
  };
  const images = [
    { src: "data:image/png;base64,AA==", alt: "A" },
    { src: "data:image/png;base64,BB==", alt: "B" },
  ];
  const renderAt = (index: number) =>
    act(() => root!.render(<ImageViewer images={images} index={index} onIndex={() => {}} onClose={() => {}} />));

  renderAt(0);
  await act(async () => {
    findButton(document, "Copy image")!.click();
  });
  await act(async () => {
    findButton(document, "Show in Finder")!.click();
  });
  await act(async () => {
    await Promise.resolve();
  });
  expect(pendingCopies.length).toBe(1);
  expect(pendingHost.length).toBe(1);

  // Switch to B and back to A while requests from the first visit to A are still pending.
  renderAt(1);
  renderAt(0);

  await act(async () => {
    pendingCopies[0]!.resolve();
    pendingHost[0]!.resolve({ ok: false, error: { code: "link.path_invalid", message: "no" } });
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(findButton(document, "Copy image")).toBeDefined();
  expect(findButton(document, "Couldn’t open image")).toBeUndefined();
});

test("ImageViewer cancels an active pan drag when switching images and ignores Shift on Space/Arrows", () => {
  let closed = 0;
  let stepped = 0;
  const document = setupDom();
  const images = [
    { src: "data:image/png;base64,AA==", alt: "A" },
    { src: "data:image/png;base64,BB==", alt: "B" },
  ];
  act(() =>
    root!.render(
      <ImageViewer
        images={images}
        index={0}
        onIndex={() => {
          stepped += 1;
        }}
        onClose={() => {
          closed += 1;
        }}
      />,
    ),
  );
  const stage = document.querySelector<HTMLElement>(".acpmux-image-viewer-stage")!;
  stage.setPointerCapture = () => {};

  // Shift+Space, Shift+ArrowLeft, Shift+ArrowRight must not close or step; Shift+"+" still zooms in.
  for (const key of [" ", "ArrowLeft", "ArrowRight"]) {
    const event = new document.defaultView!.KeyboardEvent("keydown", {
      key,
      shiftKey: true,
      bubbles: true,
      cancelable: true,
    });
    act(() => void stage.dispatchEvent(event));
    expect(event.defaultPrevented).toBe(false);
  }
  expect(closed).toBe(0);
  expect(stepped).toBe(0);

  act(() => {
    stage.dispatchEvent(
      new document.defaultView!.KeyboardEvent("keydown", { key: "+", shiftKey: true, bubbles: true, cancelable: true }),
    );
  });
  const img = () => document.querySelector<HTMLImageElement>(".acpmux-image-viewer-image")!;
  expect(img().style.transform).toContain("scale(2)");

  // Start panning image 0, then switch to image 1 mid-drag.
  const down = new document.defaultView!.MouseEvent("pointerdown", {
    bubbles: true,
    button: 0,
    clientX: 10,
    clientY: 10,
  });
  Object.defineProperty(down, "pointerId", { value: 1 });
  act(() => void stage.dispatchEvent(down));

  act(() => root!.render(<ImageViewer images={images} index={1} onIndex={() => {}} onClose={() => {}} />));
  expect(img().style.transform).toBe("translate(0px, 0px) scale(1)");

  // Subsequent pointermove from the cancelled drag must not move the newly shown image.
  const move = new document.defaultView!.MouseEvent("pointermove", {
    bubbles: true,
    clientX: 60,
    clientY: 40,
  });
  Object.defineProperty(move, "pointerId", { value: 1 });
  act(() => void stage.dispatchEvent(move));
  expect(img().style.transform).toBe("translate(0px, 0px) scale(1)");
});

test("ImageViewer ignores defaultPrevented Space and Arrow keys", () => {
  let closed = 0;
  let stepped = 0;
  const document = setupDom();
  const images = [
    { src: "data:image/png;base64,AA==", alt: "A" },
    { src: "data:image/png;base64,BB==", alt: "B" },
  ];
  act(() =>
    root!.render(
      <ImageViewer
        images={images}
        index={0}
        onIndex={() => {
          stepped += 1;
        }}
        onClose={() => {
          closed += 1;
        }}
      />,
    ),
  );
  const stage = document.querySelector<HTMLElement>(".acpmux-image-viewer-stage")!;
  for (const key of [" ", "ArrowLeft", "ArrowRight"]) {
    const event = new document.defaultView!.KeyboardEvent("keydown", {
      key,
      bubbles: true,
      cancelable: true,
    });
    event.preventDefault();
    act(() => void stage.dispatchEvent(event));
  }
  expect(closed).toBe(0);
  expect(stepped).toBe(0);
});
