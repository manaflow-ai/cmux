// Composer follow-up shortcuts:
// - ⌘↩ triggers Stop & send on the next queued follow-up when a non-steering harness is running.
// - ↑ at the upmost line of the composer pulls all queued follow-up messages into the composer in
//   order separated by blank lines (e.g. ["a", "b"] -> "a\n\nb"), while ↑ on line 2 stays in composer.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createRef } from "react";
import type { Root } from "react-dom/client";
import type { ComposerHandle } from "../src/agent-session/acpmux/Composer";
import type { MarkdownFieldElement } from "../src/agent-session/acpmux/MarkdownField";
import type { QueueEdit } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { noChat } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));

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
});

afterAll(async () => {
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
  const deadline = performance.now() + 2_000;
  while (!ready()) {
    if (performance.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await settle();
  }
}

const markdownField = () => host.querySelector<MarkdownFieldElement>(".acpmux-md-field")!.acpmuxMarkdownField!;
const combobox = () => host.querySelector<HTMLElement>('[role="combobox"]')!;

async function mountComposer({
  steering,
  queue,
  edits,
  pulled = [],
}: {
  steering: boolean;
  queue: Array<{ id: string; prompt: string }>;
  edits: Array<[string, QueueEdit]>;
  pulled?: string[];
}) {
  const { createRoot } = await import("react-dom/client");
  const { Composer } = await import("../src/agent-session/acpmux/Composer");
  const sessionId = `followup-${steering ? "steer" : "nosteer"}`;
  const snapshot = noChat([], {
    sessionId,
    isWorking: true,
    summary: {
      sessionId,
      harness: steering ? "claude" : "gemini",
      cwd: "/Users/you/src/app",
      turnCount: 1,
      steering,
    },
    queue,
  });
  const handle = createRef<ComposerHandle>();
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <Composer
        snapshot={snapshot}
        sessionId={sessionId}
        chips={Chips}
        onSend={() => true}
        onStop={() => {}}
        onProject={() => {}}
        onNewChat={() => {}}
        onQueueRemove={async (id) => {
          pulled.push(id);
          return true;
        }}
        onQueueChange={async (id, edit) => {
          edits.push([id, edit]);
          return true;
        }}
        onQueueCancelEdit={async (id, text, attachments) => {
          pulled.push(id);
          handle.current?.restore(text, attachments);
          return true;
        }}
        handle={handle}
        localName="studio"
        projectChoices={[{ cwd: "/Users/you/src/app", label: "app" }]}
      />,
    ),
  );
  await until(() => !!host.querySelector('[role="combobox"]'), "the editor");
  await until(
    () =>
      host.querySelectorAll(".acpmux-queued").length === Math.min(queue.length, queue.length > 3 ? 2 : queue.length),
    "the queue",
  );
  await settle();
  return handle;
}

test("⌘↩ in an empty composer triggers Stop & send when non-steering, and does nothing when steering", async () => {
  const edits: Array<[string, QueueEdit]> = [];
  await mountComposer({
    steering: false,
    queue: [
      { id: "q-1", prompt: "first follow up" },
      { id: "q-2", prompt: "second follow up" },
    ],
    edits,
  });

  // Stop & send button displays purely its label (no inline key hint or steer arrow).
  const stopBtn = host.querySelector<HTMLButtonElement>('[data-prompt-id="q-1"] .acpmux-queued-steer')!;
  expect(stopBtn.querySelector('svg[data-icon="composer.steer"]')).toBeNull();
  expect(stopBtn.querySelector("kbd.ui-key-hint")).toBeNull();

  await act(async () => {
    combobox().dispatchEvent(
      new dom.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, bubbles: true, cancelable: true }),
    );
  });
  await settle();
  expect(edits).toEqual([["q-1", { op: "steer" }]]);

  // Steering harness: ⌘↩ on an empty composer does not send a queued row.
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  const steerEdits: Array<[string, QueueEdit]> = [];
  await mountComposer({
    steering: true,
    queue: [{ id: "q-1", prompt: "first follow up" }],
    edits: steerEdits,
  });
  await act(async () => {
    combobox().dispatchEvent(
      new dom.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, bubbles: true, cancelable: true }),
    );
  });
  await settle();
  expect(steerEdits).toEqual([]);
});

test("ArrowUp pulls all queued rows into an empty composer as a\\n\\nb", async () => {
  const edits: Array<[string, QueueEdit]> = [];
  const pulled: string[] = [];
  await mountComposer({
    steering: false,
    queue: [
      { id: "q-1", prompt: "a" },
      { id: "q-2", prompt: "b" },
    ],
    edits,
    pulled,
  });

  await act(async () => {
    combobox().dispatchEvent(
      new dom.window.KeyboardEvent("keydown", { key: "ArrowUp", bubbles: true, cancelable: true }),
    );
  });
  await until(() => markdownField().value() === "a\n\nb", "pulled rows in composer");
  expect(pulled).toEqual(["q-1", "q-2"]);
  expect(markdownField().value()).toBe("a\n\nb");
  expect(host.querySelectorAll(".acpmux-queued").length).toBe(0);
});

test("ArrowUp pulls all 4 folded queued rows including duplicates without losing any message", async () => {
  const edits: Array<[string, QueueEdit]> = [];
  const pulled: string[] = [];
  await mountComposer({
    steering: false,
    queue: [
      { id: "q-1", prompt: "a" },
      { id: "q-2", prompt: "a" },
      { id: "q-3", prompt: "b" },
      { id: "q-4", prompt: "c" },
    ],
    edits,
    pulled,
  });

  await act(async () => {
    combobox().dispatchEvent(
      new dom.window.KeyboardEvent("keydown", { key: "ArrowUp", bubbles: true, cancelable: true }),
    );
  });
  await until(() => pulled.length === 4, "all 4 rows pulled");
  expect(pulled).toEqual(["q-1", "q-2", "q-3", "q-4"]);
  expect(markdownField().value()).toBe("a\n\na\n\nb\n\nc");
  expect(host.querySelectorAll(".acpmux-queued").length).toBe(0);
});

test("ArrowUp preserves all 4 identical messages and does not dedupe against existing draft", async () => {
  const edits: Array<[string, QueueEdit]> = [];
  const pulled: string[] = [];
  await mountComposer({
    steering: false,
    queue: [
      { id: "q-1", prompt: "same" },
      { id: "q-2", prompt: "same" },
      { id: "q-3", prompt: "same" },
      { id: "q-4", prompt: "same" },
    ],
    edits,
    pulled,
  });

  await act(async () => markdownField().writeText("same", 0, 0));
  await settle();
  await act(async () => {
    combobox().dispatchEvent(
      new dom.window.KeyboardEvent("keydown", { key: "ArrowUp", bubbles: true, cancelable: true }),
    );
  });
  await until(() => pulled.length === 4, "all 4 identical rows pulled");
  expect(markdownField().value()).toBe("same\n\nsame\n\nsame\n\nsame\n\nsame");
});

test("ArrowUp with partial removal failure restores only removed rows and keeps the unremoved row queued", async () => {
  const { createRoot } = await import("react-dom/client");
  const { Composer } = await import("../src/agent-session/acpmux/Composer");
  const sessionId = "followup-partial";
  const snapshot = noChat([], {
    sessionId,
    isWorking: true,
    summary: { sessionId, harness: "gemini", cwd: "/Users/you/src/app", turnCount: 1, steering: false },
    queue: [
      { id: "q-1", prompt: "first" },
      { id: "q-2", prompt: "second" },
      { id: "q-3", prompt: "third" },
      { id: "q-4", prompt: "fourth" },
    ],
  });
  const handle = createRef<ComposerHandle>();
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <Composer
        snapshot={snapshot}
        sessionId={sessionId}
        chips={Chips}
        onSend={() => true}
        onStop={() => {}}
        onProject={() => {}}
        onNewChat={() => {}}
        onQueueRemove={async (id) => id !== "q-1"}
        onQueueChange={async () => true}
        handle={handle}
        localName="studio"
        projectChoices={[{ cwd: "/Users/you/src/app", label: "app" }]}
      />,
    ),
  );
  await until(() => !!host.querySelector('[role="combobox"]'), "the editor");
  await until(() => host.querySelectorAll(".acpmux-queued").length === 2, "folded queue");
  await settle();

  await act(async () => {
    combobox().dispatchEvent(
      new dom.window.KeyboardEvent("keydown", { key: "ArrowUp", bubbles: true, cancelable: true }),
    );
  });
  await until(() => markdownField().value() === "second\n\nthird\n\nfourth", "3 removed rows in composer");
  expect(markdownField().value()).toBe("second\n\nthird\n\nfourth");
  expect([...host.querySelectorAll<HTMLElement>(".acpmux-queued")].map((row) => row.dataset.promptId)).toEqual(["q-1"]);
});

test("ArrowUp on line 2 stays in composer; ArrowUp on the upmost line pulls queued rows ahead of existing draft", async () => {
  const edits: Array<[string, QueueEdit]> = [];
  const pulled: string[] = [];
  await mountComposer({
    steering: false,
    queue: [
      { id: "q-1", prompt: "a" },
      { id: "q-2", prompt: "b" },
    ],
    edits,
    pulled,
  });

  // Multi-line draft with caret on line 2: ArrowUp stays in composer.
  await act(async () => markdownField().writeText("line one\nline two", 17, 17));
  await settle();
  await act(async () => {
    combobox().dispatchEvent(
      new dom.window.KeyboardEvent("keydown", { key: "ArrowUp", bubbles: true, cancelable: true }),
    );
  });
  await settle();
  expect(pulled).toEqual([]);
  expect(host.querySelectorAll(".acpmux-queued").length).toBe(2);

  // Move caret to line 1 (upmost line): ArrowUp pulls a and b ahead of the draft.
  await act(async () => markdownField().setSelection(4, 4));
  await settle();
  await act(async () => {
    combobox().dispatchEvent(
      new dom.window.KeyboardEvent("keydown", { key: "ArrowUp", bubbles: true, cancelable: true }),
    );
  });
  await until(() => pulled.length === 2, "pulled rows");
  expect(markdownField().value()).toBe("a\n\nb\n\nline one\nline two");
  expect(host.querySelectorAll(".acpmux-queued").length).toBe(0);
});
