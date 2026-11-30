// Attachments, removal and steering with the React Compiler on, as the app ships them. Each composer
// state a send must reset (the prompt, its chips) is read off the drawn DOM after the send, so a
// value the compiler caches on a stable ref (cmux#65480, scripts/check-stable-ref-reads.mjs) fails
// here the way it failed in the Nightly. jsdom tests of uncompiled code cannot see that class.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { ComposerHandle } from "../src/agent-session/acpmux/Composer";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import { teardownDom } from "./support/domTeardown";
import { transformAsync } from "@babel/core";
import { plugin } from "bun";
import { readFileSync } from "node:fs";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import { importWithDom } from "./support/importWithDom";

const { noChat, user } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));
const { withoutInlineTokens } = await importWithDom(() => import("../src/agent-session/acpmux/attachments"));
const { COMPOSER_EDITOR } = await importWithDom(() => import("../src/agent-session/acpmux/composerSelectors"));

// Composer.tsx loads as the app ships it: through the React Compiler (scripts/agent-pane/bundle.mjs,
// reactCompiler.mjs), which memoizes what the frame computes. Without it this file would pass on the
// broken code, as every other jsdom composer test did.
plugin({
  name: "react-compiler-composer",
  setup(build) {
    build.onLoad({ filter: /acpmux\/Composer\.tsx$/ }, async ({ path: file }) => {
      const result = await transformAsync(readFileSync(file, "utf8"), {
        filename: file,
        babelrc: false,
        configFile: false,
        parserOpts: { plugins: ["jsx", "typescript"] },
        plugins: [["babel-plugin-react-compiler", { target: REACT_COMPILER_TARGET }]],
      });
      return { contents: result!.code!, loader: "tsx" };
    });
  },
});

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

beforeAll(async () => {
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
  // jsdom lays nothing out: inline chips' caret (composer/inlineCaret.ts) reads a range's rects.
  const empty = () => Object.assign([], { item: () => null }) as unknown as DOMRectList;
  window.Range.prototype.getClientRects = empty;
  window.Range.prototype.getBoundingClientRect = () => new window.DOMRect(0, 0, 0, 0);
  // The React Compiler's pass over Composer.tsx takes most of a minute cold; take it once here, not
  // inside the first test's 5 s.
  await import("../src/agent-session/acpmux/Composer");
}, 180_000);

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  delete scope.cmuxExperiments;
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

function Chips() {
  return null;
}

type Sent = { text: string; attachments: ComposerAttachment[]; steer?: boolean };

const PNG = new Uint8Array(8);

/** Renders the composer over `snapshot`, its prompt empty; returns its field and what it sent. */
async function composer(snapshot: AcpmuxSnapshot) {
  const sent: Sent[] = [];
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
        onSend={(text, attachments, steer) => {
          sent.push({ text, attachments: [...(attachments ?? [])], steer });
          return true;
        }}
        onStop={() => {}}
        onProject={() => {}}
        onNewChat={() => {}}
        localName="studio"
        projectChoices={[{ cwd: "/Users/you/src/app", label: "app" }]}
      />,
    ),
  );
  await act(async () => handle!.restore("", []));
  const field = host.querySelector<HTMLElement>("[role=combobox]")!;
  return { field, sent, handle: handle! as ComposerHandle };
}

let chats = 0;

/** A chat whose agent steers, mid-turn when `working`. */
function chat(working: boolean): AcpmuxSnapshot {
  const sessionId = `attachments-steer-compiled-${++chats}`;
  const snapshot = noChat([], {
    sessionId,
    summary: {
      sessionId,
      harness: "claude",
      cwd: "/Users/you/src/app",
      turnCount: 1,
      steering: true,
    },
    rows: [user("Add retries", 1)],
    isWorking: working,
  });
  return snapshot;
}

async function pressReturn(field: HTMLElement) {
  await act(async () => {
    field.dispatchEvent(new window.KeyboardEvent("keydown", { bubbles: true, cancelable: true, key: "Enter" }));
  });
}

/** Types `words` into the editor a key at a time, as a person does, so the frame renders as they go. */
async function typeKeys(editable: HTMLElement, words: string) {
  for (let i = 1; i <= words.length; i++)
    await act(async () => {
      (editable.querySelector("p") ?? editable).textContent = words.slice(0, i);
      editable.dispatchEvent(new window.InputEvent("input", { bubbles: true, inputType: "insertText" }));
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
}

/** What the person typed, without the inline marks the composer puts in for its chips. */
const words = (sent: { text: string } | undefined) => withoutInlineTokens(sent?.text ?? "").trim();

function note(id: string): ComposerAttachment {
  return { id, kind: "text", name: `${id}.txt`, mimeType: "text/plain", size: 5, text: "hello" };
}

const chips = () => host.querySelectorAll(".acpmux-attachment-remove").length;

async function settle() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

for (const working of [false, true])
  test(`${working ? "mid-turn" : "idle"}: attach two, remove one, send: one goes, the composer empties`, async () => {
    const { field, sent, handle } = await composer(chat(working));
    const editable = host.querySelector<HTMLElement>(COMPOSER_EDITOR) ?? field;
    await act(async () => handle.attach(note("first")));
    await act(async () => handle.attach(note("second")));
    expect(handle.draft().attachments.map((a) => a.id)).toEqual(["first", "second"]);
    expect(chips(), "both chips draw").toBe(2);

    const remove = host.querySelector<HTMLButtonElement>(".acpmux-attachment-remove")!;
    await act(async () => remove.click());
    await settle();
    expect(handle.draft().attachments.map((a) => a.id)).toEqual(["second"]);
    expect(chips(), "the removed chip is gone from the drawn composer").toBe(1);

    await typeKeys(editable, "see the file");
    await pressReturn(field);
    await settle();
    expect(words(sent.at(-1))).toBe("see the file");
    expect(sent.at(-1)?.attachments.map((a) => a.id)).toEqual(["second"]);
    expect(editable.textContent, "the prompt empties after the send").toBe("");
    expect(handle.draft().attachments, "no chip stays behind after the send").toEqual([]);
    expect(chips(), "no chip draws after the send").toBe(0);

    // The next send carries only what was attached after the first.
    await act(async () => handle.attach(note("third")));
    await typeKeys(editable, "and this");
    await pressReturn(field);
    await settle();
    expect(sent.at(-1)?.attachments.map((a) => a.id)).toEqual(["third"]);
    expect(editable.textContent).toBe("");
    expect(chips()).toBe(0);
  });

test("a chip alone sends and leaves no chip behind", async () => {
  const { field, sent, handle } = await composer(chat(false));
  await act(async () => handle.attach(note("only")));
  await pressReturn(field);
  await settle();
  expect(words(sent.at(-1))).toBe("");
  expect(sent.at(-1)?.attachments.map((a) => a.id)).toEqual(["only"]);
  expect(chips()).toBe(0);
});

test("mid-turn, Return steers each prompt into the running turn and empties the composer", async () => {
  const { field, sent } = await composer(chat(true));
  const editable = host.querySelector<HTMLElement>(COMPOSER_EDITOR) ?? field;
  for (const words of ["use the staging db", "and skip the flaky test"]) {
    await typeKeys(editable, words);
    await pressReturn(field);
    await settle();
    expect(sent.at(-1)).toMatchObject({ text: words, steer: true });
    expect(editable.textContent, `the composer empties after steering "${words}"`).toBe("");
  }
  expect(sent).toHaveLength(2);
});
