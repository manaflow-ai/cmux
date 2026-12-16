// Non-steering harnesses (such as Antigravity) render newly queued follow-ups in the transcript via
// ComposerQueue rather than RowFrame. Newly queued transcript bubbles must claim the active send
// morph (matching Claude's RowFrame path) instead of leaving an unclaimed ghost flickering over the
// emptied composer box, and inline attachment chip labels must not create a spurious text ghost.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "../../../../test/support/domTeardown";
import { ComposerQueue } from "../ComposerQueue";
import { chipRef, keepSendOrigins, noteSendFromLatest, noteSendOrigins } from "./sendMorph";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "HTMLImageElement",
  "Element",
  "Node",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;

const t = (key: string) => key;

beforeAll(() => {
  dom = new JSDOM(
    "<!doctype html><body><div class='acpmux-shell'><div id='scroller'></div><div id='root'></div></div></body>",
    {
      pretendToBeVisual: true,
      url: "https://cmux.test/",
    },
  );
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
    HTMLImageElement: window.HTMLImageElement,
    Element: window.Element,
    Node: window.Node,
    MutationObserver: window.MutationObserver,
    getComputedStyle: window.getComputedStyle.bind(window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  (window.HTMLElement.prototype as unknown as { animate: unknown }).animate = () => ({
    playState: "running",
    oncancel: null,
    onfinish: null,
    cancel() {},
    effect: { getComputedTiming: () => ({ progress: 0.5 }) },
  });
});

afterEach(() => {
  keepSendOrigins();
  if (root) {
    act(() => root!.unmount());
    root = undefined;
  }
  dom.window.document.getElementById("root")!.innerHTML = "";
  dom.window.document.getElementById("scroller")!.innerHTML = "";
  for (const layer of dom.window.document.querySelectorAll("[data-send-morph-layer]")) layer.remove();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

function rect(left: number, top: number, width: number, height: number): DOMRect {
  return {
    left,
    top,
    width,
    height,
    right: left + width,
    bottom: top + height,
    x: left,
    y: top,
    toJSON: () => ({}),
  };
}

test("newly queued transcript bubble in a non-steering chat claims the active send morph", async () => {
  const { createRoot } = await import("react-dom/client");
  const doc = dom.window.document;
  doc.documentElement.style.setProperty("--agent-motion-send", "200ms");

  const scroller = doc.getElementById("scroller")!;
  const target = doc.createElement("div");
  scroller.appendChild(target);

  const card = doc.createElement("div");
  card.className = "acpmux-composer-box";
  card.getBoundingClientRect = () => rect(20, 400, 500, 96);
  const promptWrap = doc.createElement("div");
  promptWrap.className = "acpmux-composer-prompt";
  const editor = doc.createElement("div");
  editor.setAttribute("contenteditable", "true");
  editor.getBoundingClientRect = () => rect(32, 412, 476, 48);
  const chip = doc.createElement("span");
  chip.className = "acpmux-md-inline-chip";
  chip.textContent = "shot.png";
  chip.getBoundingClientRect = () => rect(32, 412, 64, 48);
  const detachChip = chipRef("img-1");
  detachChip(chip);
  editor.append(chip, doc.createTextNode("follow up with shot"));
  promptWrap.appendChild(editor);
  card.appendChild(promptWrap);
  doc.body.appendChild(card);

  try {
    const host = doc.getElementById("root")!;
    root = createRoot(host);
    await act(async () => {
      root!.render(
        <ComposerQueue
          queue={[{ id: "q-existing", prompt: "earlier queued" }]}
          chat="chat-antigravity"
          running={true}
          canSteer={false}
          transcriptTarget={target}
          t={t}
          onChange={async () => true}
        />,
      );
    });
    expect(target.querySelector('[data-queued-prompt-id="q-existing"]')?.hasAttribute("data-send-morphed")).toBe(false);

    noteSendOrigins([{ id: "img-1" }], card);
    noteSendFromLatest(true, scroller);

    await act(async () => {
      root!.render(
        <ComposerQueue
          queue={[
            { id: "q-existing", prompt: "earlier queued" },
            {
              id: "q-new",
              prompt: "follow up with shot",
              images: [
                { id: "img-1", mimeType: "image/png", name: "shot.png", src: "data:image/png;base64,iVBORw0KGgo=" },
              ],
            },
          ]}
          chat="chat-antigravity"
          running={true}
          canSteer={false}
          transcriptTarget={target}
          t={t}
          onChange={async () => true}
        />,
      );
    });

    const newBubble = target.querySelector<HTMLElement>('[data-queued-prompt-id="q-new"]');
    expect(newBubble).not.toBeNull();
    expect(newBubble!.hasAttribute("data-send-morphed")).toBe(true);
    expect(target.querySelector('[data-queued-prompt-id="q-existing"]')?.hasAttribute("data-send-morphed")).toBe(false);
  } finally {
    detachChip(null);
    card.remove();
  }
});

test("noteSendOrigins with an inline attachment only does not create a spurious text ghost over the composer box", () => {
  const doc = dom.window.document;
  doc.documentElement.style.setProperty("--agent-motion-send", "200ms");
  const scroller = doc.getElementById("scroller")!;

  const card = doc.createElement("div");
  card.className = "acpmux-composer-box";
  card.getBoundingClientRect = () => rect(20, 400, 500, 96);
  const promptWrap = doc.createElement("div");
  promptWrap.className = "acpmux-composer-prompt";
  const editor = doc.createElement("div");
  editor.setAttribute("contenteditable", "true");
  editor.getBoundingClientRect = () => rect(32, 412, 476, 48);
  const chip = doc.createElement("span");
  chip.className = "acpmux-md-inline-chip";
  chip.textContent = "screenshot.png Remove";
  chip.getBoundingClientRect = () => rect(32, 412, 64, 48);
  const detachChip = chipRef("img-only");
  detachChip(chip);
  editor.append(chip);
  promptWrap.appendChild(editor);
  card.appendChild(promptWrap);
  doc.body.appendChild(card);

  try {
    noteSendOrigins([{ id: "img-only" }], card);
    noteSendFromLatest(true, scroller);
    const layer = doc.querySelector("[data-send-morph-layer]");
    expect(layer).not.toBeNull();
    expect(layer!.querySelector('[data-send-morph-ghost="attachment"]')).not.toBeNull();
    expect(layer!.querySelector('[data-send-morph-ghost="text"]')).toBeNull();
  } finally {
    detachChip(null);
    card.remove();
  }
});
