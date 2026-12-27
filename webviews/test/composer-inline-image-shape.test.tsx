// Leo, 2026-12-18: "and it's a grey square for some reason now?" / "like normally there's no grey
// box... but eventually it just became like that after several rounds of pasting/deleting? or
// something..."
//
// When a pasted image's pre-load header read (draftShapeOf) misses its 3-frame budget under load
// (or the format has no header reader), localDraftShape falls back permanently to 1:1. Once the
// real thumbnail or decoded image dimensions are known, AttachmentChip must supersede that 1:1
// draft fallback so wide/portrait inline thumbnails render at their real shape (0.4:1..4:1) with
// object-fit: cover and zero grey letterbox bars across repeated paste/delete cycles.
import { afterAll, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  customElements: dom.window.customElements,
  MutationObserver: dom.window.MutationObserver,
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (
    /^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|PointerEvent|MouseEvent|FocusEvent)/.test(key) &&
    !(key in scope)
  )
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { AttachmentChip } = await import("../src/agent-session/acpmux/composer/attachmentIntake");
const { draftShapeOf, localDraftShape } = await import("../src/agent-session/acpmux/composer/draftMediaShape");
const { keepThumb } = await import("../src/agent-session/acpmux/composer/imagePool");
type ComposerAttachment = Parameters<typeof AttachmentChip>[0]["attachment"];

const host = dom.window.document.getElementById("root")!;
const root = createRoot(host);
const TINY_PNG_B64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

afterAll(async () => {
  await act(async () => {
    root.unmount();
  });
  await teardownDom(saved, { window: dom.window, scope });
});

/** Creates a localDraftShape that settles to the 1:1 fallback (simulating a late >3-frame header read). */
function fallbackSquareDraftShape() {
  const file = new File([], "capture.heic", { type: "image/heic" });
  const shape = draftShapeOf(file, false);
  expect(shape.read()).toBe(1);
  return shape;
}

/** Creates a valid 24-byte PNG header with the given width and height. */
function pngHeaderFile(name: string, width: number, height: number): File {
  const bytes = new Uint8Array(24);
  bytes.set([137, 80, 78, 71, 13, 10, 26, 10], 0);
  bytes.set([0, 0, 0, 13, 73, 72, 68, 82], 8);
  const view = new DataView(bytes.buffer);
  view.setUint32(16, width);
  view.setUint32(20, height);
  return new File([bytes], name, { type: "image/png" });
}

async function renderInline(attachments: ComposerAttachment[]) {
  await act(async () => {
    root.render(
      <div className="acpmux-md">
        {attachments.map((attachment) => (
          <span key={attachment.id} className="acpmux-md-inline-chip" data-state="ready" data-chip="strip">
            <AttachmentChip attachment={attachment} onRemove={() => {}} />
          </span>
        ))}
      </div>,
    );
    await Promise.resolve();
  });
}

test("real thumbnail dimensions supersede a 1:1 localDraftShape fallback for wide, square, and portrait images", async () => {
  const wideId = "wide-fallback-1";
  const squareId = "square-fallback-1";
  const portraitId = "portrait-fallback-1";

  keepThumb(wideId, { url: "data:image/png;base64,WIDE", width: 1800, height: 280 });
  keepThumb(squareId, { url: "data:image/png;base64,SQUARE", width: 400, height: 400 });
  keepThumb(portraitId, { url: "data:image/png;base64,PORTRAIT", width: 300, height: 900 });

  const attachments: ComposerAttachment[] = [
    {
      id: wideId,
      kind: "image",
      name: "wide.png",
      mimeType: "image/png",
      size: 100,
      data: TINY_PNG_B64,
      [localDraftShape]: fallbackSquareDraftShape(),
    },
    {
      id: squareId,
      kind: "image",
      name: "square.png",
      mimeType: "image/png",
      size: 100,
      data: TINY_PNG_B64,
      [localDraftShape]: fallbackSquareDraftShape(),
    },
    {
      id: portraitId,
      kind: "image",
      name: "portrait.png",
      mimeType: "image/png",
      size: 100,
      data: TINY_PNG_B64,
      [localDraftShape]: fallbackSquareDraftShape(),
    },
  ];

  await renderInline(attachments);

  const imgs = [...host.querySelectorAll<HTMLImageElement>("img")];
  expect(imgs).toHaveLength(3);

  // Wide 1800x280 -> clamped thumbRatio = 4 (never trapped at 1)
  expect(imgs[0]!.style.aspectRatio).toBe("4 / 1");
  expect(imgs[0]!.style.getPropertyValue("--acpmux-thumb-ratio")).toBe("4");

  // Square 400x400 -> thumbRatio = 1
  expect(imgs[1]!.style.aspectRatio).toBe("1 / 1");
  expect(imgs[1]!.style.getPropertyValue("--acpmux-thumb-ratio")).toBe("1");

  // Portrait 300x900 -> clamped thumbRatio = 0.4 (never trapped at 1)
  expect(imgs[2]!.style.aspectRatio).toBe("0.4 / 1");
  expect(imgs[2]!.style.getPropertyValue("--acpmux-thumb-ratio")).toBe("0.4");
});

test("repeated paste -> delete -> paste cycles never degrade to a 1:1 grey square even on delayed headers or cached complete imgs", async () => {
  // Round 1: normal paste where header resolves fast
  const fastFile = pngHeaderFile("wide-r1.png", 1800, 280);
  const fastShape = draftShapeOf(fastFile, false);
  for (let i = 0; i < 50 && fastShape.read() === 0; i += 1) await Promise.resolve();
  keepThumb("round-1", { url: "data:image/png;base64,R1", width: 1800, height: 280 });
  await renderInline([
    {
      id: "round-1",
      kind: "image",
      name: "wide-r1.png",
      mimeType: "image/png",
      size: 100,
      data: TINY_PNG_B64,
      [localDraftShape]: fastShape,
    },
  ]);
  expect(host.querySelector<HTMLImageElement>("img")!.style.aspectRatio).toBe("4 / 1");

  // Delete round 1
  await renderInline([]);
  expect(host.querySelectorAll("img")).toHaveLength(0);

  // Round 2: delayed header falls back to 1:1 after 3 frames, real thumb still restores 4:1
  keepThumb("round-2", { url: "data:image/png;base64,R2", width: 1800, height: 280 });
  await renderInline([
    {
      id: "round-2",
      kind: "image",
      name: "wide-r2.png",
      mimeType: "image/png",
      size: 100,
      data: TINY_PNG_B64,
      [localDraftShape]: fallbackSquareDraftShape(),
    },
  ]);
  expect(host.querySelector<HTMLImageElement>("img")!.style.aspectRatio).toBe("4 / 1");
  expect(host.querySelector<HTMLImageElement>("img")!.style.getPropertyValue("--acpmux-thumb-ratio")).toBe("4");

  // Delete round 2
  await renderInline([]);

  // Round 3: un-thumbnailed wide image (e.g. evicted keptThumb / restored draft) whose <img> is
  // already complete in cache without firing a new load event
  const origComplete = Object.getOwnPropertyDescriptor(dom.window.HTMLImageElement.prototype, "complete");
  const origNatW = Object.getOwnPropertyDescriptor(dom.window.HTMLImageElement.prototype, "naturalWidth");
  const origNatH = Object.getOwnPropertyDescriptor(dom.window.HTMLImageElement.prototype, "naturalHeight");
  Object.defineProperty(dom.window.HTMLImageElement.prototype, "complete", { get: () => true, configurable: true });
  Object.defineProperty(dom.window.HTMLImageElement.prototype, "naturalWidth", { get: () => 1800, configurable: true });
  Object.defineProperty(dom.window.HTMLImageElement.prototype, "naturalHeight", { get: () => 280, configurable: true });
  try {
    await renderInline([
      {
        id: "round-3-no-thumb",
        kind: "image",
        name: "wide-r3.png",
        mimeType: "image/png",
        size: 100,
        // Non-PNG headerless base64 so knownImageSize returns undefined and img.complete path is exercised
        data: "AAAA",
        [localDraftShape]: fallbackSquareDraftShape(),
      },
    ]);
    const img = host.querySelector<HTMLImageElement>("img")!;
    expect(img.style.aspectRatio).toBe("4 / 1");
    expect(img.style.getPropertyValue("--acpmux-thumb-ratio")).toBe("4");
  } finally {
    if (origComplete) Object.defineProperty(dom.window.HTMLImageElement.prototype, "complete", origComplete);
    if (origNatW) Object.defineProperty(dom.window.HTMLImageElement.prototype, "naturalWidth", origNatW);
    if (origNatH) Object.defineProperty(dom.window.HTMLImageElement.prototype, "naturalHeight", origNatH);
  }
});

test("inline composer image thumbnails use object-fit: cover so extreme panoramas and portraits show no grey letterbox bars", () => {
  const css = readFileSync(path.resolve(import.meta.dir, "../src/agent-session/acpmux/markdownField.css"), "utf8");
  const block = css.match(
    /\.acpmux-md-inline-chip\[data-chip="strip"\][\s\S]*?img:not\(\.acpmux-attachment-instant\)\s*\{[^}]*\}/,
  )?.[0];
  expect(block).toBeDefined();
  expect(block).toMatch(/object-fit:\s*cover/);
  expect(block).not.toMatch(/object-fit:\s*contain/);
});
