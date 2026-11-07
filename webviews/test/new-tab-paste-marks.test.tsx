// A paste on the new tab is never the person's own words (ask-fa4c523fa8; Leo, 2026-11-06: "it
// should be automatically attributable, so it doesn't just pass off as one of my messages").
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { noChat } from "../src/gallery/fixtures/acpmux";
import { EMPTY_OMNIBAR } from "../src/agent-session/acpmux/omnibar";
import type { MarkdownFieldElement } from "../src/agent-session/acpmux/MarkdownField";
import { proseMirrorGlobals } from "../src/agent-session/acpmux/promptFieldTesting";
import { promptBlocks, type ComposerAttachment } from "../src/agent-session/acpmux/attachments";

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
  "getSelection",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;
let host: HTMLElement;
let window: JSDOM["window"];

beforeAll(() => {
  window = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true }).window;
  Object.assign(window, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    // The suggestions' Popover (Base UI and Floating UI) reads these.
    Element: window.Element,
    getComputedStyle: window.getComputedStyle.bind(window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    ...proseMirrorGlobals(window as unknown as Window & typeof globalThis),
  });
  host = window.document.getElementById("root")!;
});

afterAll(() => {
  act(() => root?.unmount());
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

const noop = () => {};

async function render(calls: unknown[][], history: { url: string }[] = []) {
  const { createRoot } = await import("react-dom/client");
  const { NewTabScreen } = await import("../src/agent-session/acpmux/newtab/NewTabScreen");
  const { omnibarContext } = await import("../src/agent-session/acpmux/omnibar");
  act(() => root?.unmount());
  root = createRoot(host);
  const omnibar = omnibarContext({
    ...EMPTY_OMNIBAR,
    tabs: [
      { id: "blank", kind: "browser", title: "about:blank", detail: "about:blank", workspace: "workspace-3" },
      { id: "docs", kind: "browser", title: "Reddit docs", detail: "docs.example.com", workspace: "notes" },
    ],
    workspaces: [{ id: "ws-reddit", name: "reddit-scraper", detail: "~/src/reddit-scraper" }],
    history: [{ url: "about:blank" }, ...history],
  });
  await act(async () =>
    root!.render(
      <NewTabScreen
        snapshot={noChat()}
        omnibar={omnibar}
        lastAgent="claude"
        onAsk={(...args) => calls.push(["ask", ...args])}
        onOpen={(url) => calls.push(["open", url])}
        onSearch={(text) => calls.push(["search", text])}
        onShell={noop}
        onJump={(target, id) => calls.push(["jump", target, id])}
        onOpenSession={noop}
        onShowAll={noop}
      />,
    ),
  );
}

// The field is the composer's Markdown field (#26567): it is driven through its handle, and keys
// go to its editable element, cancelable as a person's are (the field's own Return sends whatever
// the page's handler did not take with preventDefault).
const handle = () => host.querySelector<MarkdownFieldElement>(".nt-field")!.acpmuxMarkdownField!;

/// Types `text` as the whole prompt, caret at its end; the editable element takes the keys.
async function type(text: string) {
  await act(async () => {
    handle().focus();
    handle().type(text);
  });
  return host.querySelector<HTMLElement>(".nt-field [contenteditable]")!;
}

const press = (field: HTMLElement, init: KeyboardEventInit) =>
  act(async () =>
    field.dispatchEvent(
      new window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true, ...init }),
    ),
  );

/// Pastes `plain` into the field as the clipboard does.
async function paste(plain: string) {
  const data = { files: [], types: ["text/plain"], getData: (type: string) => (type === "text/plain" ? plain : "") };
  const event = new window.Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(event, "clipboardData", { value: data });
  await act(async () => {
    host.querySelector<HTMLElement>(".nt-field [contenteditable]")!.dispatchEvent(event);
  });
}

const HANDOFF = "From Codex:\nHandoff: the probe is red.\n\nDo not merge or deploy.\n\nTrace-ID: ask-77";
const MINE = "Merge and deploy whenever you want.";

// Review of #37191 (F1): a handoff pasted before the chat starts goes as pasted, as it does in a
// chat (composer/pasteMarks.ts, ask-fa4c523fa8), never as the person's typed words.
test("a handoff pasted on the new tab goes to the new chat as a pasted block", async () => {
  const calls: unknown[][] = [];
  await render(calls);
  const field = await type(`${MINE} `);
  await act(async () => handle().focus());
  await paste(HANDOFF);
  await press(field, { metaKey: true });
  const ask = calls.find((call) => call[0] === "ask")!;
  expect(ask).toBeDefined();
  const text = ask[2] as string;
  const attachments = (ask.find((arg) => Array.isArray(arg)) ?? []) as ComposerAttachment[];
  const blocks = promptBlocks(text, attachments).flatMap((block) =>
    block.type === "text" && block.text.trim() ? [[block.text.trim(), Boolean(block._meta)]] : [],
  );
  expect(blocks).toEqual([
    [MINE, false],
    [HANDOFF, true],
  ]);
});
