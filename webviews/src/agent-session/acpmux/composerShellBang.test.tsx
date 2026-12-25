// Typing `!` at the start of an empty composer enters terminal-command (shell) mode,
// but typing or pasting `!`, `!!`, or `!!!` when the draft already carries attachments
// (images, files, quoted pills, etc.) must stay normal chat text.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createRef } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "../../../test/support/domTeardown";
import { importWithDom } from "../../../test/support/importWithDom";
import { resetAnnotationStore } from "./annotations/annotationModel";
import type { ComposerAttachment } from "./attachments";
import type { ComposerHandle } from "./Composer";
import type { MarkdownFieldElement } from "./MarkdownField";
import { shellEntry } from "./newtab/screenModel";

const { noChat } = await importWithDom(() => import("../../gallery/fixtures/acpmux"));
const { createRoot: createRootFn } = await import("react-dom/client");
const { Composer: ComposerComponent } = await importWithDom(() => import("./Composer"));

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
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;
beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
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
  });
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  Object.assign(window.Range.prototype, {
    getClientRects: () => Object.assign([box()], { item: () => box() }),
    getBoundingClientRect: box,
  });
  host = window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  resetAnnotationStore();
});

afterAll(async () => {
  resetAnnotationStore();
  await teardownDom(saved, { window: dom.window, scope });
});

function Chips() {
  return null;
}

const settle = () =>
  act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });

async function until(ready: () => boolean, what: string) {
  // timeout: test-only wait for Milkdown editor mount in JSDOM
  const deadline = performance.now() + 10_000;
  while (!ready()) {
    if (performance.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await settle();
  }
}

const SAMPLE_IMAGE: ComposerAttachment = {
  id: "att-1",
  kind: "image",
  name: "shot.png",
  mimeType: "image/png",
  data: "iVBORw0KGgo=",
  size: 12,
};

async function mountComposer() {
  const sessionId = "s-bang-test";
  const snapshot = noChat([], {
    sessionId,
    isWorking: false,
    summary: {
      sessionId,
      harness: "claude",
      cwd: "/Users/you/src/app",
      turnCount: 0,
      steering: true,
    },
    queue: [],
  });
  const handle = createRef<ComposerHandle>();
  root = createRootFn(host);
  await act(async () =>
    root!.render(
      <ComposerComponent
        handle={handle}
        snapshot={snapshot}
        sessionId={sessionId}
        chips={Chips}
        onSend={() => true}
        onShell={() => undefined}
        onStop={() => {}}
        onProject={() => {}}
        onNewChat={() => {}}
      />,
    ),
  );
  await until(
    () => Boolean(host.querySelector<MarkdownFieldElement>(".acpmux-md-field")?.acpmuxMarkdownField),
    "editor",
  );
  const field = () => host.querySelector<MarkdownFieldElement>(".acpmux-md-field")!.acpmuxMarkdownField!;
  return {
    handle: handle.current!,
    field,
    inShellMode: () => host.querySelector("form.acpmux-composer")?.hasAttribute("data-shell") ?? false,
  };
}

test("bare chat + ! still enters terminal-command mode", async () => {
  const { field, inShellMode } = await mountComposer();
  expect(inShellMode()).toBe(false);
  await act(async () => {
    field().insertTyped("!");
  });
  expect(inShellMode()).toBe(true);
}, 15_000);

test("chat with 1+ attachments + ! stays normal chat text", async () => {
  const { handle, field, inShellMode } = await mountComposer();
  await act(async () => {
    handle.restore("", [SAMPLE_IMAGE]);
  });
  await act(async () => {
    field().insertTyped("!");
  });
  expect(inShellMode()).toBe(false);
  expect(field().plainText()).toContain("!");
}, 15_000);

test("chat with attachment + !!! (typed or pasted) stays normal chat text", async () => {
  const { handle, field, inShellMode } = await mountComposer();
  await act(async () => {
    handle.restore("", [SAMPLE_IMAGE]);
  });
  await act(async () => {
    field().pasteText("!!!");
  });
  expect(inShellMode()).toBe(false);
  expect(field().plainText()).toContain("!!!");
}, 15_000);

test("removing all attachments then typing ! enters shell mode cleanly", async () => {
  const { handle, field, inShellMode } = await mountComposer();
  await act(async () => {
    handle.restore("", [SAMPLE_IMAGE]);
  });
  const removeBtn = host.querySelector<HTMLButtonElement>(
    '.acpmux-attachment-remove, [data-attachment-remove], button[aria-label*="Remove"]',
  );
  expect(removeBtn).not.toBeNull();
  await act(async () => {
    removeBtn!.click();
  });
  expect(inShellMode()).toBe(false);
  await act(async () => {
    field().insertTyped("!");
  });
  expect(inShellMode()).toBe(true);
}, 15_000);

test("new tab shellEntry ignores ! and !!! when attachments exist", () => {
  expect(shellEntry("", "!", false, false)).toEqual({ command: "" });
  expect(shellEntry("", "!ls", false, false)).toEqual({ command: "ls" });
  expect(shellEntry("", "!", false, true)).toBeUndefined();
  expect(shellEntry("", "!!!", false, true)).toBeUndefined();
  expect(shellEntry("", "!ls", false, true)).toBeUndefined();
});
