// u2647 follow-up: the image viewer's icon buttons name the key that presses them, to VoiceOver
// (aria-keyshortcuts) and in the tooltip, as every dialog button does: Close esc, Previous ←, Next →.
import { afterAll, afterEach, expect, jest, test } from "bun:test";
import { settleReact } from "../../../../test/support/domTeardown";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ImageViewer } from "./ImageViewer";

// Base UI's focus code schedules frames that may run after a test: the frame functions stay installed
// for the whole file, and go when it ends (the frames still pending then are cleared with them).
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
  "getComputedStyle",
  "IS_REACT_ACT_ENVIRONMENT",
];

function installFrames() {
  const globals = globalThis as Record<string, unknown>;
  globals.requestAnimationFrame ??= (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0);
  globals.cancelAnimationFrame ??= (id: number) => clearTimeout(id);
}

afterEach(async () => {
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

function render(node: React.ReactNode): Document {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of GLOBALS) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(dom.window.document.getElementById("root")!);
  act(() => root!.render(node));
  return dom.window.document;
}

function button(document: Document, label: string): HTMLButtonElement {
  const found = Array.from(document.querySelectorAll("button")).find((b) => b.getAttribute("aria-label") === label);
  if (!found) throw new Error(`no button labeled ${label}`);
  return found;
}

test("the image viewer's Close, Previous and Next name their keys", () => {
  const images = [
    { src: "a.png", alt: "A" },
    { src: "b.png", alt: "B" },
  ];
  const document = render(<ImageViewer images={images} index={0} onIndex={() => {}} onClose={() => {}} />);
  const labels = Array.from(document.querySelectorAll("button[aria-label]")).map((b) => b.getAttribute("aria-label")!);
  const close = button(
    document,
    labels.find((l) => /close/i.test(l))!,
  );
  const previous = button(
    document,
    labels.find((l) => /previous/i.test(l))!,
  );
  const next = button(
    document,
    labels.find((l) => /next/i.test(l))!,
  );
  for (const [element, aria, glyph] of [
    [close, "Escape", "esc"],
    [previous, "ArrowLeft", "←"],
    [next, "ArrowRight", "→"],
  ] as const) {
    expect(element.getAttribute("aria-keyshortcuts")).toBe(aria);
    expect(element.getAttribute("title")).toBe(`${element.getAttribute("aria-label")} ${glyph}`);
  }
});

// Leo, 2026-11-27: "just have what normal standards are for this": Space closes the viewer, as Quick Look
// does, while Space on one of the bar's buttons still presses that button.
test("Space closes the image viewer, but not on a bar button", () => {
  let closed = 0;
  const document = render(
    <ImageViewer images={[{ src: "a.png", alt: "A" }]} index={0} onIndex={() => {}} onClose={() => closed++} />,
  );
  const space = (target: Element) =>
    act(() => {
      target.dispatchEvent(new document.defaultView!.KeyboardEvent("keydown", { key: " ", bubbles: true }));
    });
  space(button(document, "Copy image"));
  expect(closed).toBe(0);
  space(document.querySelector(".acpmux-image-viewer-stage")!);
  expect(closed).toBe(1);
  // The popup draws no glass of its own (a `.ui-glass` dialog is the opaque sheet veil); only its bar does.
  expect(document.querySelector(".acpmux-image-viewer")!.classList.contains("ui-glass")).toBe(false);
  expect(document.querySelector(".acpmux-image-viewer-bar")!.classList.contains("ui-glass")).toBe(true);
});

test("ImageViewer copy feedback resets after COPIED_MS", async () => {
  const { COPIED_MS } = await import("./copyButtonModel");
  jest.useFakeTimers();
  const prevClipboardItem = scope.ClipboardItem;
  const prevImage = scope.Image;
  try {
    let writes = 0;
    scope.ClipboardItem = class {
      constructor(public items: Record<string, unknown>) {}
    };
    const document = render(
      <ImageViewer
        images={[{ src: "data:image/png;base64,AA==", alt: "Shot" }]}
        index={0}
        onIndex={() => {}}
        onClose={() => {}}
      />,
    );
    scope.Image = document.defaultView!.Image;
    Object.defineProperty(document.defaultView!.navigator, "clipboard", {
      configurable: true,
      value: {
        write: async () => {
          writes += 1;
        },
      },
    });

    const copyButton = button(document, "Copy image");
    expect(copyButton.getAttribute("title")).toBe("Copy image");
    await act(async () => {
      copyButton.click();
      await Promise.resolve();
    });
    expect(writes).toBe(1);
    expect(button(document, "Copied").getAttribute("title")).toBe("Copied");

    await act(async () => {
      jest.advanceTimersByTime(COPIED_MS);
    });
    expect(button(document, "Copy image").getAttribute("title")).toBe("Copy image");
  } finally {
    jest.useRealTimers();
    if (prevClipboardItem === undefined) delete scope.ClipboardItem;
    else scope.ClipboardItem = prevClipboardItem;
    if (prevImage === undefined) delete scope.Image;
    else scope.Image = prevImage;
  }
});

test("ImageViewer clamps out-of-bounds index and closes when images become empty", () => {
  const images = [
    { src: "a.png", alt: "A" },
    { src: "b.png", alt: "B" },
  ];
  const synced: number[] = [];
  let closed = 0;
  const document = render(
    <ImageViewer images={images} index={1} onIndex={(next) => synced.push(next)} onClose={() => closed++} />,
  );
  expect(document.querySelector(".acpmux-image-viewer-title")?.textContent).toBe("B");

  // Shrinking to 1 image while viewing index 1 clamps immediately and syncs parent index to 0.
  act(() =>
    root!.render(
      <ImageViewer images={[images[0]!]} index={1} onIndex={(next) => synced.push(next)} onClose={() => closed++} />,
    ),
  );
  expect(document.querySelector(".acpmux-image-viewer-title")?.textContent).toBe("A");
  expect(synced).toEqual([0]);
  expect(closed).toBe(0);

  // Removing all images notifies onClose so parent state does not stay stuck open.
  act(() =>
    root!.render(<ImageViewer images={[]} index={0} onIndex={(next) => synced.push(next)} onClose={() => closed++} />),
  );
  expect(closed).toBe(1);
});

test("ImageViewer ignores IME composition keys", () => {
  let closed = 0;
  let stepped = 0;
  const images = [
    { src: "a.png", alt: "A" },
    { src: "b.png", alt: "B" },
  ];
  const document = render(<ImageViewer images={images} index={0} onIndex={() => stepped++} onClose={() => closed++} />);
  const stage = document.querySelector(".acpmux-image-viewer-stage")!;
  const composingSpace = new document.defaultView!.KeyboardEvent("keydown", {
    key: " ",
    bubbles: true,
    isComposing: true,
  });
  Object.defineProperty(composingSpace, "keyCode", { value: 229 });
  act(() => void stage.dispatchEvent(composingSpace));
  const composingRight = new document.defaultView!.KeyboardEvent("keydown", {
    key: "ArrowRight",
    bubbles: true,
    isComposing: true,
  });
  Object.defineProperty(composingRight, "keyCode", { value: 229 });
  act(() => void stage.dispatchEvent(composingRight));
  expect(closed).toBe(0);
  expect(stepped).toBe(0);
});
