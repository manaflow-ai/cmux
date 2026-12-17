// l10n-allow-file: synthetic file names for a behavioral regression.
// Lawrence, 2026-12-06: "if i drag a file or image in to a chat gui input area, it must immediately
// focus the chat input gui area". A file drop that a composer takes (a chat's, New Tab's) puts the
// keyboard in its message box at once, the caret at the end of the text already typed, which stays.
// A box that already has the keyboard keeps the person's caret (as Home's message box does,
// MessagesLab DropFocusTests). A drop the box does not take (parked under New Tab, locked) moves
// nothing. The host makes the pane focused (AgentPaneView `onDropFocus`); this is the page's half.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useImperativeHandle, type Ref } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { AttachmentIntakeOptions } from "../src/agent-session/acpmux/composer/attachmentIntakeModel";
import type { DropFocusField } from "../src/agent-session/acpmux/composer/dropFocus";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { useAttachmentIntake } = await importWithDom(
  () => import("../src/agent-session/acpmux/composer/attachmentIntakeModel"),
);

const scope = globalThis as Record<string, unknown>;
const keys = ["window", "document", "navigator", "HTMLElement", "IS_REACT_ACT_ENVIRONMENT", "Node", "Element"] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let roots: Root[] = [];

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  const { window } = dom;
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: window.Node,
    Element: window.Element,
  });
});

afterEach(() => {
  act(() => {
    for (const root of roots) root.unmount();
  });
  roots = [];
  dom.window.document.getElementById("root")!.replaceChildren();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

type Probe = ReturnType<typeof useAttachmentIntake>;
function Harness({ options, handle }: { options: AttachmentIntakeOptions; handle: Ref<Probe> }) {
  const intake = useAttachmentIntake(options);
  useImperativeHandle(handle, () => intake);
  return null;
}

/// A message box as MarkdownField's handle shows it to the intake: a contenteditable holding the
/// typed text, whose caret is a plain-text offset (`setCaret` past the end puts it at the end).
function messageBox(text: string) {
  const document = dom.window.document;
  const main = document.createElement("div");
  main.className = "acpmux-main";
  const card = document.createElement("div");
  card.className = "acpmux-composer";
  const editable = document.createElement("div");
  editable.contentEditable = "true";
  editable.tabIndex = 0;
  editable.textContent = text;
  card.append(editable);
  const other = document.createElement("textarea");
  main.append(card, other);
  document.getElementById("root")!.append(main);
  let caret = 0;
  const field: DropFocusField = {
    element: () => editable,
    focus: () => editable.focus(),
    setCaret: (offset) => {
      caret = Math.min(offset, editable.textContent?.length ?? 0);
    },
  };
  return { main, card, editable, other, field, caret: () => caret, text: () => editable.textContent };
}

function mount(box: ReturnType<typeof messageBox>, extra: Partial<AttachmentIntakeOptions> = {}) {
  const handle: { current: Probe | null } = { current: null };
  const host = dom.window.document.createElement("div");
  dom.window.document.body.append(host);
  const root = createRoot(host);
  roots.push(root);
  const options: AttachmentIntakeOptions = {
    allowImages: true,
    scope: "chat",
    pasteTarget: () => undefined,
    dropZone: () => box.main,
    dropTarget: () => box.card,
    dropField: () => box.field,
    ...extra,
  };
  act(() => root.render(<Harness options={options} handle={handle} />));
  return handle;
}

function dragEvent(type: string, files: File[] = []) {
  const event = new dom.window.Event(type, { bubbles: true, cancelable: true });
  const data = { types: ["Files"], items: [{ kind: "file", type: "image/png" }], dropEffect: "move", files };
  Object.defineProperty(event, "dataTransfer", { value: data });
  Object.defineProperty(event, "clientX", { value: 10 });
  Object.defineProperty(event, "clientY", { value: 10 });
  return event;
}

/// The person's whole drag of `files` onto the page: enter, a move, the drop.
function dropFiles(files: File[]) {
  const document = dom.window.document;
  act(() => void document.dispatchEvent(dragEvent("dragenter")));
  act(() => void document.dispatchEvent(dragEvent("dragover")));
  act(() => void document.dispatchEvent(dragEvent("drop", files)));
}

const picture = () =>
  new dom.window.File([new Uint8Array([0x89, 0x50, 0x4e, 0x47])], "shot.png", { type: "image/png" });

describe("a file dropped on a chat puts the keyboard in its message box", () => {
  test("the box takes the keyboard, the caret at the end, the typed text kept", () => {
    const box = messageBox("Here is the log");
    mount(box);
    box.other.focus();
    expect(dom.window.document.activeElement).toBe(box.other);

    dropFiles([picture()]);

    expect(dom.window.document.activeElement).toBe(box.editable);
    expect(box.caret()).toBe("Here is the log".length);
    expect(box.text()).toBe("Here is the log");
  });

  test("nothing focused before (the pane was not focused): the box takes the keyboard", () => {
    const box = messageBox("");
    mount(box);
    (dom.window.document.activeElement as HTMLElement | null)?.blur();

    dropFiles([picture()]);

    expect(dom.window.document.activeElement).toBe(box.editable);
  });

  test("a box that already has the keyboard keeps the person's caret", () => {
    const box = messageBox("Hello world");
    mount(box);
    box.editable.focus();
    box.field.setCaret(5);

    dropFiles([picture()]);

    expect(dom.window.document.activeElement).toBe(box.editable);
    expect(box.caret()).toBe(5);
  });

  test("a drop the box does not take moves nothing", () => {
    const locked = messageBox("typed");
    mount(locked, { locked: () => true });
    locked.other.focus();
    dropFiles([picture()]);
    expect(dom.window.document.activeElement).toBe(locked.other);
  });

  test("a parked box (hidden under New Tab) moves nothing", () => {
    const parked = messageBox("typed");
    parked.card.style.visibility = "hidden";
    mount(parked);
    parked.other.focus();
    dropFiles([picture()]);
    expect(dom.window.document.activeElement).toBe(parked.other);
  });
});
