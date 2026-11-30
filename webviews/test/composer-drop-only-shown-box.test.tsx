// l10n-allow-file: synthetic file names for a behavioral regression.
// cmux#66531: dragging an image onto New Tab's composer also drew the drop ring around an empty,
// unseen chat area. New Tab keeps the chat view built and parked under it (App.tsx `parked`:
// `visibility: hidden`, `inert`), and every composer's intake hears the one document drag, so the
// parked composer lit up (its overlay portals into the shared `.acpmux-main`, outside the hidden
// stage) and took the drop too. A drag highlights only the box that will take the drop: a composer
// whose box is not shown draws no ring and takes no file.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useImperativeHandle, type Ref } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { AttachmentIntakeOptions } from "../src/agent-session/acpmux/composer/attachmentIntakeModel";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { useAttachmentIntake } = await importWithDom(
  () => import("../src/agent-session/acpmux/composer/attachmentIntakeModel"),
);
const { shownForDrop } = await importWithDom(() => import("../src/agent-session/acpmux/composer/dropOverlayState"));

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

/// The agent pane as New Tab draws it: one `.acpmux-main` holding New Tab's box and, parked under
/// it, the chat view's stage with its composer's box (App.tsx PARKED_STYLE, PaneBody `inert`).
function pane() {
  const document = dom.window.document;
  const main = document.createElement("div");
  main.className = "acpmux-main";
  const newTabBox = document.createElement("div");
  newTabBox.className = "nt-box";
  const stage = document.createElement("div");
  stage.className = "acpmux-stage";
  stage.style.visibility = "hidden";
  stage.setAttribute("inert", "");
  const chatBox = document.createElement("div");
  chatBox.className = "acpmux-composer";
  stage.append(chatBox);
  main.append(newTabBox, stage);
  document.getElementById("root")!.append(main);
  return { main, newTabBox, stage, chatBox };
}

function mount(box: Element, main: Element) {
  const handle: { current: Probe | null } = { current: null };
  const host = dom.window.document.createElement("div");
  dom.window.document.body.append(host);
  const root = createRoot(host);
  roots.push(root);
  const options: AttachmentIntakeOptions = {
    allowImages: true,
    scope: "chat",
    pasteTarget: () => undefined,
    dropZone: () => main,
    dropTarget: () => box,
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

const turn = () => new Promise((resolve) => setTimeout(resolve, 0));

describe("a drag lights only the box that takes the drop", () => {
  test("a box in a parked chat view (hidden, inert) or out of the page is not shown; New Tab's is", () => {
    const { newTabBox, stage, chatBox } = pane();
    expect(shownForDrop(newTabBox)).toBe(true);
    expect(shownForDrop(chatBox)).toBe(false);
    // Hidden alone, inert alone, display none: each keeps it out.
    stage.removeAttribute("inert");
    expect(shownForDrop(chatBox)).toBe(false);
    stage.style.visibility = "";
    stage.setAttribute("inert", "");
    expect(shownForDrop(chatBox)).toBe(false);
    stage.removeAttribute("inert");
    stage.style.display = "none";
    expect(shownForDrop(chatBox)).toBe(false);
    stage.style.display = "";
    expect(shownForDrop(chatBox)).toBe(true);
    chatBox.remove();
    expect(shownForDrop(chatBox)).toBe(false);
    expect(shownForDrop(null)).toBe(false);
  });

  test("an image dragged onto New Tab rings New Tab's box only, never the parked chat's", () => {
    const { main, newTabBox, chatBox } = pane();
    const newTab = mount(newTabBox, main);
    const parked = mount(chatBox, main);
    act(() => void dom.window.document.dispatchEvent(dragEvent("dragenter")));
    act(() => void dom.window.document.dispatchEvent(dragEvent("dragover")));
    expect(newTab.current!.drop.phase).toBe("over");
    expect(parked.current!.drop.phase).toBe("hidden");
    act(() => void dom.window.document.dispatchEvent(dragEvent("dragleave")));
    expect(newTab.current!.drop.phase).toBe("hidden");
  });

  test("the drop lands in New Tab's composer only; the parked chat takes no file", async () => {
    const { main, newTabBox, chatBox } = pane();
    const newTab = mount(newTabBox, main);
    const parked = mount(chatBox, main);
    const image = new dom.window.File([new Uint8Array([1, 2, 3])], "shot.png", {
      type: "image/png",
    }) as unknown as File;
    act(() => void dom.window.document.dispatchEvent(dragEvent("dragenter")));
    act(() => void dom.window.document.dispatchEvent(dragEvent("drop", [image])));
    expect(newTab.current!.drop.phase).toBe("landing");
    expect(parked.current!.drop.phase).toBe("hidden");
    for (let i = 0; i < 10; i += 1) await act(turn);
    const took = (probe: Probe) => probe.attachments.length + probe.pending.length;
    expect(took(newTab.current!)).toBeGreaterThan(0);
    expect(took(parked.current!)).toBe(0);
  });

  test("once the chat shows (unparked), its composer rings again", () => {
    const { main, stage, chatBox } = pane();
    stage.style.visibility = "";
    stage.removeAttribute("inert");
    const chat = mount(chatBox, main);
    act(() => void dom.window.document.dispatchEvent(dragEvent("dragenter")));
    expect(chat.current!.drop.phase).toBe("over");
    act(() => void dom.window.document.dispatchEvent(dragEvent("dragleave")));
  });
});
