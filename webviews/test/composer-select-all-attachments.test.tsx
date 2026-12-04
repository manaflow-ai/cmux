// Leo, 2026-11-01: "i wanna be able to select all in composer which also selects all the attachments
// as the copy as well". Select All in the composer covers the attachments with the text: the ones
// placed in the text wear the selection, Copy puts the text and each attachment on the pasteboard
// (the host's `composer.copy`), a paste of that copy into another composer brings both back in the
// same order, and Cut takes both out (composer/composerCopy.ts, composer/inlineNode.ts).
import { afterAll, afterEach, beforeAll, beforeEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { setComposerSettings } from "../src/agent-session/acpmux/composerSettings";
import { act, createRef, type ComponentProps } from "react";
import type { Root } from "react-dom/client";
import type { ComposerHandle } from "../src/agent-session/acpmux/Composer";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import type { MarkdownFieldElement } from "../src/agent-session/acpmux/MarkdownField";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { noChat } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));
const { inlineToken } = await importWithDom(() => import("../src/agent-session/acpmux/attachments"));
const { composerCopy, forgetCopy, immediateCopyHtml, pastePlan, rememberCopy, writeComposerCopy } = await importWithDom(
  () => import("../src/agent-session/acpmux/composer/composerCopy"),
);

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
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "localStorage",
  "createImageBitmap",
  "OffscreenCanvas",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

// The inline view: Select All, Copy and Cut carry the attachments with the text there. The strip
// view (the default) keeps them apart from the text (composer-strip-view-keys.test.tsx).
beforeEach(() => setComposerSettings({ attachmentView: "inline" }));
afterEach(() => setComposerSettings({ attachmentView: "strip" }));

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  const { window } = dom;
  Object.assign(scope, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: window.Node,
    Element: window.Element,
    MutationObserver: window.MutationObserver,
    getComputedStyle: window.getComputedStyle.bind(window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    localStorage: window.localStorage,
    ...imageEngine(),
  });
  host = window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

function Chips() {
  return null;
}

// A PNG's signature and header, padded past a spacer image's size: a copied screenshot.
const PNG = Uint8Array.from([
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  0,
  0,
  0,
  0x0d,
  0x49,
  0x48,
  0x44,
  0x52,
  // Its size, 640x480 (the composer reads it before it decodes the picture), then filler.
  0,
  0,
  2,
  0x80,
  0,
  0,
  1,
  0xe0,
  ...Array(504).fill(7),
]);
/// The engine's image decoder and canvas, which jsdom lacks. Every attached image is decoded and
/// re-encoded to strip its metadata (composer/imageWork.ts prepareImage, since #24652); with no
/// engine to draw it is no image. This one reads the file's bytes as a real decode does, and each
/// canvas encodes back to the screenshot's own PNG.
function imageEngine() {
  return {
    createImageBitmap: async (source: Blob) => {
      await source.arrayBuffer();
      return { width: 640, height: 480, close() {} };
    },
    OffscreenCanvas: class {
      constructor(
        public width: number,
        public height: number,
      ) {}
      getContext() {
        return { drawImage() {}, fillRect() {}, fillStyle: "" };
      }
      async convertToBlob({ type }: { type: string }) {
        return new Blob([PNG], { type });
      }
    },
  };
}

const pngBase64 = btoa(String.fromCharCode(...PNG));
/// Yields to React until `ready()` holds; fails after 2 s with what it waited for.
async function until(ready: () => boolean, what: string) {
  const deadline = performance.now() + 2_000;
  while (!ready()) {
    if (performance.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  }
}

let composerCount = 0;
type ComposerProps = ComponentProps<typeof import("../src/agent-session/acpmux/Composer").Composer>;

/// `extra`: more props; `newChat`, a chat not started yet (no session id), whose text goes to
/// `onUnsentDraft`.
async function openComposer(
  sent: { text: string; attachments: ComposerAttachment[] }[] = [],
  extra: Partial<ComposerProps> = {},
  newChat = false,
) {
  const { createRoot } = await import("react-dom/client");
  const { Composer } = await import("../src/agent-session/acpmux/Composer");
  const handle = createRef<ComposerHandle>();
  const sessionId = newChat ? undefined : `chat-${++composerCount}`;
  const snapshot = noChat(
    [],
    sessionId ? { sessionId, summary: { sessionId, harness: "codex", cwd: "/Users/you/src/app", turnCount: 0 } } : {},
  );
  root ??= createRoot(host);
  await act(async () =>
    root!.render(
      <Composer
        snapshot={snapshot}
        {...(sessionId ? { sessionId } : {})}
        chips={Chips}
        onSend={(text, attachments) => {
          sent.push({ text, attachments: attachments ?? [] });
          return true;
        }}
        onStop={() => {}}
        onProject={() => {}}
        onNewChat={() => {}}
        localName="studio"
        projectChoices={[{ cwd: "/Users/you/src/app", label: "app" }]}
        handle={handle}
        {...extra}
      />,
    ),
  );
  return handle;
}

const field = () => host.querySelector<HTMLElement>('[role="combobox"]')!;
const markdownField = () => host.querySelector<MarkdownFieldElement>(".acpmux-md-field")!.acpmuxMarkdownField!;

const screenshot = (name = "image.png") => new File([PNG], name, { type: "image/png" });

const IMAGE: ComposerAttachment = {
  id: "shot",
  kind: "image",
  name: "Screenshot.png",
  mimeType: "image/png",
  size: PNG.length,
  data: pngBase64,
};
const LINK: ComposerAttachment = {
  id: "link:/Users/you/notes.md",
  kind: "link",
  name: "notes.md",
  mimeType: "text/markdown",
  size: 12,
  path: "/Users/you/notes.md",
};
const MARK = "\uFFFC";

/// What the page posted to the host (`window.webkit.messageHandlers.agentSession`).
let posted: { method: string; params: Record<string, unknown> }[] = [];
let copiedID = "";
function recordHost() {
  posted = [];
  (dom.window as unknown as { webkit: unknown }).webkit = {
    messageHandlers: {
      agentSession: {
        postMessage: (message: { method: string; params: Record<string, unknown> }) => {
          // The composer's other host calls (a project's icon) are not the copy's.
          if (message.method === "composer.copy") {
            posted.push({ method: message.method, params: message.params });
            copiedID = crypto.randomUUID();
          }
          // As AgentPaneComposerCopy.swift answers: each item kept, under its plain name.
          const items = (message.params.items as { name: string }[] | undefined) ?? [];
          return {
            ok: true,
            value: { copyID: copiedID, files: items.map((item, index) => ({ item: index, name: item.name })) },
          };
        },
      },
    },
  };
}

/// A copy or cut on the prompt as WebKit delivers it; what the page wrote to the event's clipboard.
async function clip(type: "copy" | "cut") {
  const written = new Map<string, string>();
  const event = new dom.window.Event(type, { bubbles: true, cancelable: true });
  Object.defineProperty(event, "clipboardData", {
    value: { setData: (kind: string, value: string) => void written.set(kind, value), getData: () => "" },
  });
  await act(async () => {
    host.querySelector(".ProseMirror")!.dispatchEvent(event);
  });
  return { event, written };
}

/// A paste of what the host wrote for a copy: its text, then each attachment as a file.
async function pasteBack(plain: string, files: File[], copyID?: string) {
  const html = copyID ? `<span data-cmux-composer-copy="${copyID}"></span>` : "";
  const data = {
    files,
    types: [...(files.length ? ["Files"] : []), ...(plain ? ["text/plain"] : [])],
    getData: (type: string) => (type === "text/plain" ? plain : type === "text/html" ? html : ""),
  };
  const event = new dom.window.Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(event, "clipboardData", { value: data });
  await act(async () => {
    field().dispatchEvent(event);
  });
}

afterEach(() => {
  delete (dom.window as unknown as { webkit?: unknown }).webkit;
  dom.window.localStorage.clear();
});

test("Select All marks every attachment placed in the text as selected", async () => {
  const composer = await openComposer();
  await act(async () =>
    composer.current!.restore(`look ${inlineToken(IMAGE.id)} and ${inlineToken(LINK.id)} here`, [IMAGE, LINK]),
  );
  await until(() => field().querySelectorAll("[data-inline-attachment]").length === 2, "the placed attachments");
  expect(field().querySelectorAll(".acpmux-md-inline-selected")).toHaveLength(0);
  await act(async () => markdownField().selectAll());
  expect(field().querySelectorAll(".acpmux-md-inline-selected")).toHaveLength(2);
});

test("Select All marks the strip's attachments selected too, and Copy carries them first", async () => {
  recordHost();
  const composer = await openComposer();
  // Restored with no token in the text: the attachment shows in the strip alone.
  await act(async () => composer.current!.restore("only text", [IMAGE]));
  await until(
    () => Boolean(host.querySelector(".acpmux-attachments") ?? field().querySelector("[data-inline-attachment]")),
    "the attachment shown",
  );
  // The composer places a strip attachment in the text once it is ready (inlineAttachments.tsx
  // `ready`): read where it is now.
  await act(async () => markdownField().selectAll());
  const strip = host.querySelector(".acpmux-attachments");
  const placed = field().querySelectorAll(".acpmux-md-inline-selected").length;
  expect(placed + (strip?.hasAttribute("data-selected") ? 1 : 0)).toBeGreaterThan(0);
  const { event } = await clip("copy");
  expect(event.defaultPrevented).toBe(true);
  expect(posted.map((post) => post.method)).toEqual(["composer.copy"]);
  expect(posted[0]!.params.items).toEqual([{ name: "Screenshot.png", mimeType: "image/png", data: pngBase64 }]);
});

test("Copy of the whole draft puts its text and each attachment on the pasteboard, in order", async () => {
  recordHost();
  const composer = await openComposer();
  await act(async () =>
    composer.current!.restore(`look ${inlineToken(IMAGE.id)} and ${inlineToken(LINK.id)} here`, [IMAGE, LINK]),
  );
  await until(() => field().querySelectorAll("[data-inline-attachment]").length === 2, "the placed attachments");
  await act(async () => markdownField().selectAll());
  const { event, written } = await clip("copy");
  expect(event.defaultPrevented).toBe(true);
  expect(written.get("text/plain")).toBe("look  and  here");
  expect(posted).toEqual([
    {
      method: "composer.copy",
      params: {
        text: "look  and  here",
        items: [
          { name: "Screenshot.png", mimeType: "image/png", data: pngBase64 },
          { name: "notes.md", mimeType: "text/markdown", path: "/Users/you/notes.md" },
        ],
      },
    },
  ]);
  // Nothing was taken out by a copy.
  expect(composer.current!.wakeState().attachments ?? []).toHaveLength(2);
});

test("a copy of text alone stays the field's own copy", () => {
  expect(composerCopy([{ text: "here more" }], false, [IMAGE])).toBeUndefined();
});

test("Cut of the whole draft takes the text and the attachments out together", async () => {
  recordHost();
  const composer = await openComposer();
  await act(async () =>
    composer.current!.restore(`look ${inlineToken(IMAGE.id)} and ${inlineToken(LINK.id)} here`, [IMAGE, LINK]),
  );
  await until(() => field().querySelectorAll("[data-inline-attachment]").length === 2, "the placed attachments");
  await act(async () => markdownField().selectAll());
  await clip("cut");
  expect(posted.map((post) => post.method)).toEqual(["composer.copy"]);
  await until(() => (composer.current!.wakeState().attachments ?? []).length === 0, "the attachments cut");
  expect(markdownField().value()).toBe("");
});

test("a copy pasted into another composer brings the text and the attachments back in the same order", async () => {
  recordHost();
  const first = await openComposer();
  await act(async () =>
    first.current!.restore(`look ${inlineToken(IMAGE.id)} and ${inlineToken("pic2")} here`, [
      IMAGE,
      { ...IMAGE, id: "pic2", name: "Second.png" },
    ]),
  );
  await until(() => field().querySelectorAll("[data-inline-attachment]").length === 2, "the placed attachments");
  await act(async () => markdownField().selectAll());
  const { written } = await clip("copy");
  // Another chat's composer: none of these attachments is its own.
  act(() => root?.unmount());
  root = undefined;
  const second = await openComposer();
  // WebKit gives a page a pasteboard of file URLs as its files with no text (it keeps the paths
  // private): the text comes back from the copy kept here (review at f90c7e8c).
  void written;
  await pasteBack("", [screenshot("Screenshot.png"), screenshot("Second.png")], copiedID);
  await until(() => (second.current!.wakeState().attachments ?? []).length === 2, "the pasted attachments");
  await until(() => field().querySelectorAll("[data-inline-attachment]").length === 2, "both in the text");
  const value = markdownField().value();
  const shape = new RegExp(`^look ${MARK}[^${MARK}]+${MARK} and ${MARK}[^${MARK}]+${MARK} here$`);
  expect(value).toMatch(shape);
  // In their copied order: the first file where the first image was.
  const ids = [...value.matchAll(new RegExp(`${MARK}([^${MARK}]+)${MARK}`, "g"))].map((match) => match[1]);
  const names = ids.map(
    (id) =>
      (second.current!.wakeState().attachments ?? []).find(
        (chip) => encodeURIComponent(chip.id) === id || chip.id === id,
      )?.name,
  );
  expect(names).toEqual(["Screenshot.png", "Second.png"]);
});

test("a copy pasted back into the same composer brings copies of its attachments by id", async () => {
  recordHost();
  const composer = await openComposer();
  await act(async () => composer.current!.restore(`a ${inlineToken(IMAGE.id)} b`, [IMAGE]));
  await until(() => Boolean(field().querySelector("[data-inline-attachment]")), "the placed attachment");
  await act(async () => markdownField().selectAll());
  const { written } = await clip("copy");
  // Pasted at the end, after the original.
  await act(async () => markdownField().setCaret(markdownField().value().length));
  await pasteBack(written.get("text/plain")!, [], copiedID);
  await until(() => (composer.current!.wakeState().attachments ?? []).length === 2, "the copy of the image");
  expect(markdownField().value()).toMatch(
    new RegExp(`^a ${MARK}shot${MARK} ba ${MARK}shot%7Ecopy-[0-9a-f]{8}${MARK} b$`),
  );
});

test("a copy pasted back that ends in a cmux link gets a space after the link", async () => {
  // Leo: "pasting these types of links that get visually formatted should be automatically adding a
  // space after when pasting". The copy goes back in by the composer's plan, not the field's paste.
  const link = "cmux-nightly://workspace/ws_81e941825bd898c341c7809813e9c17f";
  recordHost();
  const composer = await openComposer();
  await act(async () => composer.current!.restore(`a ${inlineToken(IMAGE.id)} ${link}`, [IMAGE]));
  await until(() => Boolean(field().querySelector("[data-inline-attachment]")), "the placed attachment");
  await act(async () => markdownField().selectAll());
  const { written } = await clip("copy");
  await act(async () => markdownField().setCaret(markdownField().value().length));
  await act(async () => markdownField().insertTyped(" "));
  await pasteBack(written.get("text/plain")!, [], copiedID);
  await until(() => (composer.current!.wakeState().attachments ?? []).length === 2, "the copy of the image");
  const text = markdownField().plainText();
  expect(text.endsWith(` ${link} `)).toBe(true);
  expect(markdownField().caret()).toBe(text.length);
});

test("a fresh clipboard screenshot never restores a previous prompt with the same image name", async () => {
  recordHost();
  const composer = await openComposer();
  await act(async () =>
    composer.current!.restore(`old prompt ${inlineToken(IMAGE.id)}`, [{ ...IMAGE, name: "image.png" }]),
  );
  await until(() => Boolean(field().querySelector("[data-inline-attachment]")), "the first inline screenshot");
  await act(async () => markdownField().selectAll());
  await clip("copy");
  act(() => root?.unmount());
  root = undefined;
  const next = await openComposer();
  expect(markdownField().plainText()).toBe("");

  // Control-Shift-Command-4 replaces the clipboard with a screenshot and no prompt text.
  await pasteBack("", [screenshot()]);
  expect(markdownField().plainText()).not.toContain("old prompt");
  await until(() => (next.current!.wakeState().attachments ?? []).length === 1, "the new screenshot");
  expect(next.current!.wakeState().attachments?.[0]?.id).not.toBe(IMAGE.id);
});

test("pastePlan: only a paste of the remembered copy is put back in order", () => {
  const store = dom.window.localStorage;
  const copy = composerCopy([{ text: "a " }, { id: "x" }, { text: " b" }], false, [{ ...IMAGE, id: "x" }])!;
  const copyID = crypto.randomUUID();
  const transfer = (plain: string, files: File[], marker: string | undefined = copyID) =>
    ({
      files,
      getData: (type: string) =>
        type === "text/plain"
          ? plain
          : type === "text/html" && marker
            ? `<span data-cmux-composer-copy="${marker}"></span>`
            : "",
    }) as unknown as DataTransfer;
  const file = screenshot("Screenshot.png");
  // Before the host answers which files it wrote, files are not known as the copy's.
  rememberCopy(copy, undefined, store);
  expect(pastePlan(transfer("", [file]), () => false, store)).toBeUndefined();
  rememberCopy(copy, ["Screenshot.png"], store, copyID);
  // WebKit's paste of file URLs: the files, no text. The text is the copy's.
  expect(pastePlan(transfer("", [file]), () => false, store)).toEqual([{ text: "a " }, { file }, { text: " b" }]);
  expect(pastePlan(transfer("", [file], ""), () => false, store)).toBeUndefined();
  expect(pastePlan(transfer("", [file], crypto.randomUUID()), () => false, store)).toBeUndefined();
  // Other files, another count, or another text: not that copy.
  expect(pastePlan(transfer("", [screenshot("other.png")]), () => false, store)).toBeUndefined();
  expect(pastePlan(transfer("", [file, file]), () => false, store)).toBeUndefined();
  expect(pastePlan(transfer("other", [file]), () => false, store)).toBeUndefined();
  // No files: the copy's own text in a composer that still has the attachment, by its id.
  expect(pastePlan(transfer("a  b", []), (id) => id === "x", store)).toEqual([
    { text: "a " },
    { id: "x" },
    { text: " b" },
  ]);
  expect(pastePlan(transfer("a  b", []), () => false, store)).toBeUndefined();
  // A file the host left out is left out of the paste; the text stays.
  rememberCopy(copy, [null], store, copyID);
  expect(pastePlan(transfer("a  b", []), () => false, store)).toBeUndefined();
  // A copy of text alone forgets it.
  forgetCopy(store);
  expect(pastePlan(transfer("a  b", []), (id) => id === "x", store)).toBeUndefined();
});

function pendingCopies() {
  const replies: ((reply: unknown) => void)[] = [];
  (dom.window as unknown as { webkit: unknown }).webkit = {
    messageHandlers: { agentSession: { postMessage: () => new Promise((resolve) => replies.push(resolve)) } },
  };
  return replies;
}

test("an older native copy reply cannot replace a newer copy's prompt", async () => {
  const replies = pendingCopies();
  const old = composerCopy([{ text: "old prompt" }, { id: IMAGE.id }], false, [IMAGE])!;
  const current = composerCopy([{ text: "current prompt" }, { id: IMAGE.id }], false, [IMAGE])!;
  writeComposerCopy(old);
  writeComposerCopy(current);
  const copyID = crypto.randomUUID();
  const value = { copyID, files: [{ item: 0, name: IMAGE.name }] };
  await act(async () => replies[1]!({ ok: true, value }));
  await act(async () => replies[0]!({ ok: true, value: { ...value, copyID: crypto.randomUUID() } }));
  const file = screenshot(IMAGE.name);
  const data = {
    files: [file],
    getData: (type: string) => (type === "text/html" ? `<span data-cmux-composer-copy="${copyID}"></span>` : ""),
  } as unknown as DataTransfer;
  expect(pastePlan(data, () => false)).toEqual([{ text: "current prompt" }, { file }]);
});

test("a native copy reply arriving after a text-only copy cannot restore its old prompt", async () => {
  const replies = pendingCopies();
  writeComposerCopy(composerCopy([{ text: "old prompt" }, { id: IMAGE.id }], false, [IMAGE])!);
  forgetCopy();
  await act(async () =>
    replies[0]!({ ok: true, value: { copyID: crypto.randomUUID(), files: [{ item: 0, name: IMAGE.name }] } }),
  );
  expect(dom.window.localStorage.getItem("cmux.composer.copy.v1")).toBeNull();
});

test("composerCopy retains a large image with its other attachments for staged copying", () => {
  const huge = { ...IMAGE, id: "huge", data: "A".repeat(Math.ceil((32 << 20) / 3) * 4 + 4) };
  const copy = composerCopy([{ id: "huge" }, { id: LINK.id }], false, [huge, LINK])!;
  expect(copy.items.map((item) => item.name)).toEqual([huge.name, "notes.md"]);
});

test("composerCopy: a whole selection carries the strip's attachments before the text's", () => {
  const strip = { ...LINK, id: "strip" };
  const copy = composerCopy([{ text: "a " }, { id: IMAGE.id }], true, [IMAGE, strip])!;
  expect(copy.items.map((item) => item.name)).toEqual(["notes.md", "Screenshot.png"]);
  expect(copy.parts).toEqual([{ item: 0, id: "strip" }, { text: "a " }, { item: 1, id: IMAGE.id }]);
  // Not whole: the strip's stay out.
  expect(composerCopy([{ text: "a " }, { id: IMAGE.id }], false, [IMAGE, strip])!.items).toHaveLength(1);
});

// https://github.com/manaflow-ai/cmux/issues/74005: "sometimes we only copy the text or we only
// copy the image when we paste". The host writes a copy's files to the pasteboard only after it read
// and wrote each one; until then (or for good, when it refused) the pasteboard held what the copy
// event wrote, the text alone. The copy event now writes the images beside the text itself.
for (const [order, draft] of [
  ["an image before the text", `${inlineToken(IMAGE.id)} the menu bar should likely disappear`],
  ["text around an image", `the menu bar ${inlineToken(IMAGE.id)} should likely disappear`],
] as const)
  test(`a copy of ${order} pasted before the host's write lands brings the image and the text`, async () => {
    // The host never answers: only the copy event's own clipboard exists.
    pendingCopies();
    const first = await openComposer();
    await act(async () => first.current!.restore(draft, [IMAGE]));
    await until(() => Boolean(field().querySelector("[data-inline-attachment]")), "the placed attachment");
    await act(async () => markdownField().selectAll());
    const { written } = await clip("copy");
    const text = written.get("text/plain")!;
    expect(text.replace(/\s+/g, " ").trim()).toBe("the menu bar should likely disappear");
    expect(written.get("text/html")).toContain(`<img src="data:image/png;base64,${pngBase64}"`);
    // Chief's or another chat's composer: the paste is exactly what the copy event wrote.
    act(() => root?.unmount());
    root = undefined;
    const second = await openComposer();
    const data = {
      files: [],
      types: ["text/plain", "text/html"],
      getData: (type: string) => written.get(type) ?? "",
    };
    const event = new dom.window.Event("paste", { bubbles: true, cancelable: true });
    Object.defineProperty(event, "clipboardData", { value: data });
    await act(async () => {
      field().dispatchEvent(event);
    });
    await until(() => (second.current!.wakeState().attachments ?? []).length === 1, "the pasted image");
    await until(() => Boolean(field().querySelector("[data-inline-attachment]")), "the image in the prompt");
    expect(markdownField().plainText().replace(/\s+/g, " ").trim()).toBe("the menu bar should likely disappear");
    expect(second.current!.wakeState().attachments![0]!.mimeType).toBe("image/png");
  });

test("immediateCopyHtml: each image with bytes in order with the text; none without one", () => {
  const second = { ...IMAGE, id: "two", name: 'a"<b>.png', mimeType: "image/jpeg" };
  const copy = composerCopy([{ text: "x <y> " }, { id: IMAGE.id }, { text: " & z" }, { id: second.id }], false, [
    IMAGE,
    second,
  ])!;
  expect(immediateCopyHtml(copy)).toBe(
    `<span style="white-space: pre-wrap">x &lt;y&gt; <img src="data:image/png;base64,${pngBase64}" alt="Screenshot.png"> &amp; z` +
      `<img src="data:image/jpeg;base64,${pngBase64}" alt="a&quot;&lt;b&gt;.png"></span>`,
  );
  // A file by its path (no bytes here) or an SVG stays the host's to write.
  expect(immediateCopyHtml(composerCopy([{ text: "a" }, { id: LINK.id }], false, [LINK])!)).toBeUndefined();
  const svg = { ...IMAGE, id: "svg", mimeType: "image/svg+xml" };
  expect(immediateCopyHtml(composerCopy([{ id: "svg" }], false, [svg])!)).toBeUndefined();
});

// Issue 74005, the other half: "sometimes we only copy the image". Chromium (the chat pages'
// engine) gives a paste of file URLs only its files: no text, no HTML, so no copy marker. The copy
// made here is known again by each file's name, size and modification time, which the host says.
test("pastePlan: a paste of only the copy's files (Chromium) brings its text back, a look-alike does not", () => {
  const store = dom.window.localStorage;
  const copy = composerCopy([{ text: "a " }, { id: "x" }, { text: " b" }], false, [{ ...IMAGE, id: "x" }])!;
  const modified = Date.now() - 5_000;
  rememberCopy(copy, ["Screenshot.png"], store, crypto.randomUUID(), [{ size: PNG.length, modified }]);
  const filesOnly = (files: File[]) => ({ files, types: ["Files"], getData: () => "" }) as unknown as DataTransfer;
  const file = new File([PNG], "Screenshot.png", { type: "image/png", lastModified: modified });
  expect(pastePlan(filesOnly([file]), () => false, store)).toEqual([{ text: "a " }, { file }, { text: " b" }]);
  // Another picture of that name (a new screenshot): another size or time.
  const other = new File([PNG, PNG], "Screenshot.png", { type: "image/png", lastModified: modified });
  expect(pastePlan(filesOnly([other]), () => false, store)).toBeUndefined();
  const later = new File([PNG], "Screenshot.png", { type: "image/png", lastModified: modified + 60_000 });
  expect(pastePlan(filesOnly([later]), () => false, store)).toBeUndefined();
  // A host that said no sizes: files alone are never enough.
  rememberCopy(copy, ["Screenshot.png"], store, crypto.randomUUID());
  expect(pastePlan(filesOnly([file]), () => false, store)).toBeUndefined();
});

test("a copy with a file pasted where the engine gives only its files brings the text and the file", async () => {
  const modified = Date.now() - 1_000;
  (dom.window as unknown as { webkit: unknown }).webkit = {
    messageHandlers: {
      agentSession: {
        postMessage: (message: { method: string; params: { items?: { name: string }[] } }) => ({
          ok: true,
          value:
            message.method === "composer.copy"
              ? {
                  copyID: crypto.randomUUID(),
                  files: (message.params.items ?? []).map((item, index) => ({
                    item: index,
                    name: item.name,
                    size: PNG.length,
                    modified,
                  })),
                }
              : {},
        }),
      },
    },
  };
  const first = await openComposer();
  await act(async () => first.current!.restore(`${inlineToken(IMAGE.id)} the menu bar`, [IMAGE]));
  await until(() => Boolean(field().querySelector("[data-inline-attachment]")), "the placed attachment");
  await act(async () => markdownField().selectAll());
  await clip("copy");
  await until(() => (dom.window.localStorage.getItem("cmux.composer.copy.v1") ?? "").includes('"stats"'), "the reply");
  act(() => root?.unmount());
  root = undefined;
  const second = await openComposer();
  const event = new dom.window.Event("paste", { bubbles: true, cancelable: true });
  const file = new File([PNG], "Screenshot.png", { type: "image/png", lastModified: modified });
  Object.defineProperty(event, "clipboardData", { value: { files: [file], types: ["Files"], getData: () => "" } });
  await act(async () => {
    field().dispatchEvent(event);
  });
  await until(() => (second.current!.wakeState().attachments ?? []).length === 1, "the pasted image");
  expect(markdownField().plainText().trim()).toBe("the menu bar");
});
