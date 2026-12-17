// The Chief editor's picture picker under the page's Content Security Policy. The pages that host
// the editor (Home's right side, Settings > Chief > Chiefs) send `img-src 'self' data:` and never
// `blob:` (PageCSP.swift). The picker read each still through `URL.createObjectURL(file)`, so the
// `<img>` never loaded and every PNG and JPEG, of any size, was refused as a wrong type (cmux
// 2.0.0 build 117: a 224 KB PNG and a 61 KB JPEG). The stand-in `Image` here loads what that policy
// allows and fails the rest, as WebKit and Chromium do.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { ChiefEditorService } from "../src/pages/home-channels/chiefEditing";
import table from "../src/pages/home-channels/generated/strings.json";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { ChiefPage } = await importWithDom(() => import("../src/pages/home-channels/ChiefPage"));
const { createStrings } = await importWithDom(() => import("../src/pages/shared/i18n"));
const { readStill, STILL_MAX_BYTES } = await import("../src/pages/home-channels/picture");

const strings = createStrings(table, ["en"]);
const { t } = strings;

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const GLOBALS = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Element",
  "Node",
  "Event",
  "Image",
  "FileReader",
  "IS_REACT_ACT_ENVIRONMENT",
];
const savedObjectURL = { create: URL.createObjectURL, revoke: URL.revokeObjectURL };

/** The sources `img-src 'self' data:` lets an `<img>` load. */
const allowedByPageCSP = (url: string) => url.startsWith("data:");

/** An `<img>` under the page CSP: a data: URL loads at `size`, anything else (a blob: URL) fails. */
function pageImage(size: { width: number; height: number }) {
  return class {
    naturalWidth = 0;
    naturalHeight = 0;
    onload: (() => void) | null = null;
    onerror: (() => void) | null = null;
    set src(url: string) {
      queueMicrotask(() => {
        if (!allowedByPageCSP(url)) return this.onerror?.();
        this.naturalWidth = size.width;
        this.naturalHeight = size.height;
        this.onload?.();
      });
    }
  };
}

/** The browser's FileReader for the page's own File objects (JSDOM's takes only its own Blobs). */
class PageFileReader {
  result: string | null = null;
  onload: (() => void) | null = null;
  onerror: (() => void) | null = null;
  readAsDataURL(file: Blob) {
    file.arrayBuffer().then(
      (bytes) => {
        this.result = `data:${file.type};base64,${Buffer.from(bytes).toString("base64")}`;
        this.onload?.();
      },
      () => this.onerror?.(),
    );
  }
}

function installDom(size: { width: number; height: number }): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { pretendToBeVisual: true });
  for (const key of GLOBALS) saved.set(key, scope[key]);
  const w = dom.window;
  Object.assign(scope, {
    window: w,
    document: w.document,
    navigator: w.navigator,
    HTMLElement: w.HTMLElement,
    Element: w.Element,
    Node: w.Node,
    Event: w.Event,
    Image: pageImage(size),
    FileReader: PageFileReader,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  // JSDOM has no object URLs; the browser's look like this.
  URL.createObjectURL = () => `blob:cmux-page://cmux.home-channels/${crypto.randomUUID()}`;
  URL.revokeObjectURL = () => {};
  return w.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) act(() => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  URL.createObjectURL = savedObjectURL.create;
  URL.revokeObjectURL = savedObjectURL.revoke;
});

const service = {
  grants: true,
  create: async () => true,
  update: async () => true,
  close: () => {},
  history: async () => [],
  undo: async () => undefined,
  backends: async () => [],
  harnessIds: async () => [],
  addBackend: async () => "x",
  checkBackend: async () => ({ ok: true, steps: [] }),
  removeBackend: async () => {},
} as unknown as ChiefEditorService;

async function flush() {
  for (let i = 0; i < 6; i += 1) await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
}

/** A file whose bytes begin like a PNG or JPEG (the page only reads its size and loads it). */
function picture(name: string, type: string, bytes: number): File {
  const data = new Uint8Array(bytes);
  data.set(type === "image/png" ? [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] : [0xff, 0xd8, 0xff, 0xe0]);
  return new File([data], name, { type });
}

async function pick(container: HTMLElement, file: File) {
  const input = container.querySelector<HTMLInputElement>('input[type="file"]')!;
  Object.defineProperty(input, "files", { value: [file], configurable: true });
  await act(async () => {
    input.dispatchEvent(new window.Event("change", { bubbles: true }));
  });
  await flush();
}

for (const file of [picture("photo.png", "image/png", 224 * 1024), picture("photo.jpg", "image/jpeg", 61 * 1024)]) {
  test(`a ${file.type} of ${file.size / 1024} KB opens in the crop editor, not refused as a wrong type`, async () => {
    const container = installDom({ width: 1200, height: 900 });
    await act(async () => {
      root = createRoot(container);
      root.render(<ChiefPage service={service} strings={strings} />);
    });
    await flush();
    await pick(container, file);
    // FileReader reads in its own time: wait for the editor or a refusal, at most 2 s.
    for (let i = 0; i < 200 && !container.querySelector(".lg-picture-crop, .ce-error"); i += 1) await flush();
    expect(container.querySelector(".ce-error")?.textContent ?? null).toBeNull();
    expect(container.textContent).not.toContain(t("chief.picture.type"));
    const preview = container.querySelector<HTMLImageElement>(".lg-picture-crop img");
    expect(preview).not.toBeNull();
    expect(allowedByPageCSP(preview!.getAttribute("src") ?? "")).toBe(true);
  });
}

test("readStill hands the editor a data: URL and still refuses what it should", async () => {
  const size = async (url: string) => (allowedByPageCSP(url) ? { width: 800, height: 600 } : null);
  const read = async (file: Blob) => `data:${file.type};base64,AAAA`;
  const png = new Blob([new Uint8Array(16)], { type: "image/png" });
  expect(await readStill(png, size, read)).toEqual({
    url: "data:image/png;base64,AAAA",
    size: { width: 800, height: 600 },
  });
  const huge = new Blob([new Uint8Array(STILL_MAX_BYTES + 1)], { type: "image/png" });
  expect(await readStill(huge, size, read)).toEqual({ error: "tooBig" });
  expect(await readStill(png, async () => ({ width: 100_000, height: 100_000 }), read)).toEqual({ error: "pixels" });
  expect(await readStill(png, async () => null, read)).toEqual({ error: "unreadable" });
  expect(await readStill(png, size, async () => null)).toEqual({ error: "unreadable" });
});
