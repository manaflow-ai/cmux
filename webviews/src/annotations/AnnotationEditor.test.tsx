// l10n-allow-file: test fixtures.
// The annotation editor's files (AnnotationOverlay.tsx): attach by paste and by drop, the chip's ×,
// and the editor closed mid-read.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import {
  AnnotationEditor,
  type AnnotationLabels,
  type AnnotationOverlayStore,
  type AnnotationSurface,
  type OverlayAnnotation,
} from "./AnnotationOverlay";
import { settleReact } from "../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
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

const labels = new Proxy(
  {},
  {
    get: (_, key) =>
      key === "removeAttachment" || key === "marker" ? (x: unknown) => `${String(key)} ${x}` : String(key),
  },
) as AnnotationLabels;

const surface = {
  clip: () => ({ top: 0, bottom: 800 }),
  bounds: () => ({ left: 0, right: 800 }),
} as unknown as AnnotationSurface<OverlayAnnotation, { rect: DOMRect }>;

function setup(annotation: OverlayAnnotation, attach: (id: string, files: File[]) => Promise<string | undefined>) {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "DragEvent",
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
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const doc = dom.window.document;
  const range = doc.createRange();
  const selection = { left: 100, top: 300, right: 200, bottom: 320, width: 100, height: 20 } as DOMRect;
  const detached: string[] = [];
  const sends: string[] = [];
  const store = {
    draft: { annotations: [annotation] },
    setComment() {},
    remove() {},
    open() {},
    focus() {},
    closed() {},
    send: (_: OverlayAnnotation, comment: string) => void sends.push(comment),
    attach,
    detach: (_id: string, fileId: string) => void detached.push(fileId),
  } as unknown as AnnotationOverlayStore<OverlayAnnotation, { rect: DOMRect }>;
  const render = async (mode: "create" | "edit" = "create") => {
    await act(async () => {
      root = createRoot(doc.getElementById("root")!);
      root.render(
        <AnnotationEditor
          store={store}
          surface={surface}
          focusTick={undefined}
          annotation={annotation}
          mode={mode}
          marker={{ id: annotation.id, number: 1, x: 100, y: 300, selection, range, shown: true }}
          hidden={false}
          doc={doc}
          labels={labels}
        />,
      );
    });
    return doc;
  };
  return { render, detached, sends, win: dom.window };
}

const file = (win: Window & typeof globalThis, name: string) => new win.File(["x"], name, { type: "text/plain" });

function paste(win: Window & typeof globalThis, files: File[], text: string) {
  const event = new win.Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(event, "clipboardData", { value: { files, getData: () => text } });
  return event;
}

test("a pasted file goes on the comment, the pasted words stay the field's", async () => {
  const got: File[][] = [];
  const { render, win } = setup({ id: "a1" }, async (_id, files) => void got.push(files));
  const doc = await render();
  const field = doc.querySelector("textarea")!;
  const only = paste(win as never, [file(win as never, "pic.png")], "");
  await act(async () => void field.dispatchEvent(only));
  expect(got.length).toBe(1);
  expect(only.defaultPrevented).toBe(true);
  const both = paste(win as never, [file(win as never, "pic2.png")], "pic2.png");
  await act(async () => void field.dispatchEvent(both));
  expect(got.length).toBe(2);
  expect(both.defaultPrevented).toBe(false);
});

test("files dropped on the editor go on the comment and never reach the composer's drop listeners", async () => {
  const got: File[][] = [];
  const { render, win } = setup({ id: "a1" }, async (_id, files) => void got.push(files));
  const doc = await render();
  let outside = 0;
  doc.addEventListener("drop", () => (outside += 1));
  const drop = new win.Event("drop", { bubbles: true, cancelable: true });
  Object.defineProperty(drop, "dataTransfer", { value: { types: ["Files"], files: [file(win as never, "a.txt")] } });
  await act(async () => void doc.querySelector(".cv-annotation-editor")!.dispatchEvent(drop));
  expect(got.length).toBe(1);
  expect(outside).toBe(0);
});

test("a chip's x removes that file from the comment", async () => {
  const { render, detached } = setup(
    { id: "a1", attachments: [{ id: "f1", name: "notes.txt", kind: "text", mimeType: "text/plain" }] },
    async () => undefined,
  );
  const doc = await render();
  const remove = doc.querySelector<HTMLElement>(
    ".cv-annotation-editor__file button, .cv-annotation-editor__file [role=button]",
  );
  expect(remove).not.toBeNull();
  await act(async () => remove!.click());
  expect(detached).toEqual(["f1"]);
});

test("Send stays enabled mid-read (the composer's send waits), and the editor closed mid-read takes no note", async () => {
  let finish: (note?: string) => void = () => undefined;
  const { render, sends, win } = setup({ id: "a1" }, () => new Promise((resolve) => (finish = resolve)));
  const doc = await render("edit");
  await act(
    async () =>
      void doc.querySelector("textarea")!.dispatchEvent(paste(win as never, [file(win as never, "a.txt")], "")),
  );
  expect(doc.querySelector("[data-reading]")).not.toBeNull();
  const send = doc.querySelector<HTMLButtonElement>(".cv-annotation-editor__send")!;
  expect(send.disabled).toBe(false);
  await act(async () => send.click());
  expect(sends.length).toBe(1);
  await act(async () => root!.unmount());
  root = undefined;
  // The read ends after the editor is gone: no state set on the unmounted editor, nothing thrown.
  await act(async () => finish("refused"));
});
