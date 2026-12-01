// The composer empties once a prompt is sent, idle or mid-turn, with the React Compiler on.
// cmux NEXT Nightly ab447c47 (cmux#65480) gave the prompt field `promptText.getText()` as its value;
// the compiler caches that call on `promptText`, a ref that never changes, so the field kept its
// first value and a send's clear ("" again) never reached the editor: the message went and showed
// as a bubble, and its text stayed in the composer. Every jsdom composer test ran uncompiled code
// and passed.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { importWithDom } from "./support/importWithDom";
const { noChat, user } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { ComposerHandle } from "../src/agent-session/acpmux/Composer";
import { teardownDom } from "./support/domTeardown";
import { transformAsync } from "@babel/core";
import { plugin } from "bun";
import { readFileSync } from "node:fs";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import { actTurn, until } from "./support/until";
import { COMPOSER_EDITOR } from "../src/agent-session/acpmux/composerSelectors";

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
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

function Chips() {
  return null;
}

type Sent = { text: string; steer?: boolean };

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
        onSend={(text, _attachments, steer) => {
          sent.push({ text, steer });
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
  return { field, sent };
}

let chats = 0;

/** A chat whose agent steers, mid-turn when `working`. */
function chat(working: boolean): AcpmuxSnapshot {
  const sessionId = `clears-after-send-${++chats}`;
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

for (const working of [false, true])
  test(`${working ? "mid-turn" : "idle"}: each sent prompt leaves the composer empty`, async () => {
    const { field, sent } = await composer(chat(working));
    const editable = host.querySelector<HTMLElement>(COMPOSER_EDITOR) ?? field;
    for (const words of ["whats the status of this pr", "and the checks"]) {
      await typeKeys(editable, words);
      expect(editable.textContent).toBe(words);
      await pressReturn(field);
      await until(() => sent.at(-1)?.text === words, actTurn);
      await actTurn();
      expect(sent.at(-1)?.text).toBe(words);
      expect(editable.textContent, `the composer empties after sending "${words}"`).toBe("");
    }
  }, 30_000);
