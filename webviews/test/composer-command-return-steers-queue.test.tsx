// l10n-allow-file: test fixture prompts, not shipped UI.
// ⌘Return steers what waits (Lawrence, 2026-12-04: "after sending a queued message, cmd enter needs to
// make it steer immediately"). A prompt sent mid-turn that waits in the queue (⌘Return in the default
// Follow-Up Messages, Return in Queue mode, or any key to an agent that cannot steer) goes into the
// running turn on the next ⌘Return with an empty prompt: each of the person's waiting prompts, oldest
// first, through the queue row's own Steer (`_acpmux/queue_edit` `steer`). An agent that cannot steer
// stops its turn for the oldest, and the rest run after it in order. ⌘Return with a draft still does
// what Follow-Up Messages says (composer-follow-up-mode.test.tsx), a held key steers nothing, a row
// already sent now is not sent again, and ⌘Return on a focused queued row steers that row.
// Before: ⌘Return with an empty prompt mid-turn did nothing, and on a focused row it was swallowed.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { setComposerSettings } from "../src/agent-session/acpmux/composerSettings";
import { noChat, user } from "../src/gallery/fixtures/acpmux";
import type { AcpmuxSnapshot, QueueEdit } from "../src/agent-session/acpmux/model";
import type { ComposerHandle } from "../src/agent-session/acpmux/Composer";
import { teardownDom } from "./support/domTeardown";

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
  "KeyboardEvent",
  "InputEvent",
  "createImageBitmap",
  "OffscreenCanvas",
  "cmuxExperiments",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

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
    KeyboardEvent: window.KeyboardEvent,
    InputEvent: window.InputEvent,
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
  });
  host = window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  delete scope.cmuxExperiments;
  setComposerSettings({ followUpMode: "steer" });
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

function Chips() {
  return null;
}

const PNG = new Uint8Array(8);

type Edit = { id: string; op: QueueEdit["op"] };
type Sent = { text: string; steer?: boolean };

/** Renders the composer over `snapshot` with `typed` in it; returns its field, its sends and its queue edits. */
async function composer(snapshot: AcpmuxSnapshot, typed = "", answer = true) {
  const sent: Sent[] = [];
  const edits: Edit[] = [];
  let handle: ComposerHandle | null = null;
  const { createRoot } = await import("react-dom/client");
  const { Composer } = await import("../src/agent-session/acpmux/Composer");
  root ??= createRoot(host);
  await act(async () =>
    root!.render(
      <Composer
        handle={(value) => void (handle = value)}
        snapshot={snapshot}
        sessionId={snapshot.sessionId ?? snapshot.summary?.sessionId}
        chips={Chips}
        onSend={(text, _attachments, steer) => {
          sent.push({ text, steer });
          return true;
        }}
        onQueueChange={async (id, edit) => {
          edits.push({ id, op: edit.op });
          return answer;
        }}
        onQueueRemove={async () => true}
        onStop={() => {}}
        onProject={() => {}}
        onNewChat={() => {}}
        localName="studio"
        projectChoices={[{ cwd: "/Users/you/src/app", label: "app" }]}
      />,
    ),
  );
  if (typed) await act(async () => handle!.restore(typed, []));
  const field = host.querySelector<HTMLElement>("[role=combobox]")!;
  return { field, sent, edits };
}

let chats = 0;

/** A chat mid-turn with the person's prompts `queued` (and one teammate's, never theirs to steer). */
function chat(queued: string[], steering = true, working = true): AcpmuxSnapshot {
  const sessionId = `cmd-return-steer-${++chats}`;
  return noChat([], {
    sessionId,
    summary: { sessionId, harness: steering ? "claude" : "agy", cwd: "/Users/you/src/app", turnCount: 1, steering },
    rows: [user("Add retries", 1)],
    isWorking: working,
    queue: [
      ...queued.map((prompt, index) => ({ id: `q${index + 1}`, prompt })),
      { id: "theirs", prompt: "Their prompt", author: { id: "teammate", name: "Sam" } },
    ] as AcpmuxSnapshot["queue"],
  });
}

async function press(target: HTMLElement, init: KeyboardEventInit) {
  await act(async () => {
    target.dispatchEvent(
      new window.KeyboardEvent("keydown", { bubbles: true, cancelable: true, key: "Enter", ...init }),
    );
  });
  // The steers go one after another: let each answer settle.
  for (let i = 0; i < 5; i++) await act(async () => await new Promise((done) => setTimeout(done, 0)));
}

test("⌘Return with an empty prompt mid-turn steers every waiting prompt of the person's, oldest first", async () => {
  const { field, sent, edits } = await composer(chat(["Also cover the timeout", "And the retry count"]));
  await press(field, { metaKey: true });
  expect(sent).toEqual([]);
  expect(edits).toEqual([
    { id: "q1", op: "steer" },
    { id: "q2", op: "steer" },
  ]);
});

test("an agent that cannot steer stops its turn for the oldest; the rest wait to run after it", async () => {
  const { field, edits } = await composer(chat(["Also cover the timeout", "And the retry count"], false));
  await press(field, { metaKey: true });
  expect(edits).toEqual([{ id: "q1", op: "steer" }]);
});

test("a held ⌘Return steers nothing, and a second press does not send a steered prompt again", async () => {
  const { field, edits } = await composer(chat(["Also cover the timeout"]));
  await press(field, { metaKey: true, repeat: true });
  expect(edits).toEqual([]);
  await press(field, { metaKey: true });
  await press(field, { metaKey: true });
  expect(edits).toEqual([{ id: "q1", op: "steer" }]);
});

test("⌘Return with a draft still follows Follow-Up Messages and leaves the queue alone", async () => {
  const { field, sent, edits } = await composer(chat(["Also cover the timeout"]), "And the retry count");
  await press(field, { metaKey: true });
  // Default Follow-Up Messages: ⌘Return queues the draft (composer-follow-up-mode.test.tsx).
  expect(sent).toEqual([{ text: "And the retry count", steer: false }]);
  expect(edits).toEqual([]);
});

test("Follow-Up Messages set to Queue: an empty ⌘Return steers what waits too", async () => {
  setComposerSettings({ followUpMode: "queue" });
  const { field, edits } = await composer(chat(["Also cover the timeout"]));
  await press(field, { metaKey: true });
  expect(edits).toEqual([{ id: "q1", op: "steer" }]);
});

test("an idle chat's empty ⌘Return steers nothing", async () => {
  const { field, edits } = await composer(chat(["Also cover the timeout"], true, false));
  await press(field, { metaKey: true });
  expect(edits).toEqual([]);
});

test("⌘Return on a focused queued row steers that row", async () => {
  const { edits } = await composer(chat(["Also cover the timeout", "And the retry count"]));
  const row = host.querySelector<HTMLElement>('.acpmux-queued[data-prompt-id="q2"]')!;
  expect(row).not.toBeNull();
  await press(row, { metaKey: true });
  expect(edits).toEqual([{ id: "q2", op: "steer" }]);
});
