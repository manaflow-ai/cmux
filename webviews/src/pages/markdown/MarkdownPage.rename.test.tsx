import { act } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "../../../test/support/domTeardown";
import { createStrings } from "../shared/i18n";
import type { PageClient } from "../shared/pageClient";
import { MarkdownPage } from "./MarkdownPage";
import table from "./generated/strings.json";
import { MARKDOWN_CONFIG_OP, MARKDOWN_RENAME_OP } from "./host";
import { MarkdownStore } from "./store";

const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
const globals = globalThis as Record<string, unknown>;
const replacements = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  KeyboardEvent: dom.window.KeyboardEvent,
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in globals, globals[key]] as const);
Object.assign(globals, replacements);

const { createRoot } = await import("react-dom/client");
const strings = createStrings(table);

let root: ReturnType<typeof createRoot> | null = null;
let container: HTMLDivElement | null = null;

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope: globals });
});

function mockClient(onRename: (nextPath: string) => Promise<{ path: string } | { error: string }>): PageClient {
  let currentPath = "/workspace/notes.md";
  return {
    async call<R>(op: string, params?: unknown): Promise<R> {
      if (op === MARKDOWN_CONFIG_OP) {
        return {
          path: currentPath,
          text: "# Notes\n",
          hash: "h1",
          workspaceRoot: "/workspace",
          readOnly: false,
          omnibar: false,
        } as R;
      }
      if (op === MARKDOWN_RENAME_OP) {
        const nextPath = (params as { newPath?: string })?.newPath ?? "";
        const res = await onRename(nextPath);
        if ("error" in res) throw new Error(res.error);
        currentPath = res.path;
        return { path: res.path } as R;
      }
      return {} as R;
    },
    async subscribe() {
      return () => undefined;
    },
    handle() {
      return () => undefined;
    },
  };
}

function setInputValue(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;
  setter.call(input, value);
  input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
}

test("InlineFileRename refocuses the re-enabled input after a failed rename, does not re-submit on blur, and returns focus to the file button on Escape", async () => {
  let renameAttempts = 0;
  let resolveRename!: (res: { path: string } | { error: string }) => void;
  const client = mockClient(() => {
    renameAttempts += 1;
    return new Promise((resolve) => {
      resolveRename = resolve;
    });
  });

  const store = new MarkdownStore(client);
  container = document.createElement("div");
  document.body.append(container);
  root = createRoot(container);

  await act(async () => {
    root!.render(<MarkdownPage store={store} strings={strings} editorRef={() => undefined} />);
    await store.start();
  });

  const fileButton = container.querySelector<HTMLButtonElement>(".md-file-button")!;
  expect(fileButton).not.toBeNull();
  await act(async () => {
    fileButton.click();
  });

  const input = container.querySelector<HTMLInputElement>(".md-file-input")!;
  expect(input).not.toBeNull();
  expect(document.activeElement).toBe(input);

  // Submit an invalid rename -> input disables while busy, then fails.
  await act(async () => {
    setInputValue(input, "bad/name.md");
  });
  await act(async () => {
    input.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  expect(renameAttempts).toBe(1);
  expect(input.disabled).toBe(true);
  // Simulate browser dropping focus to body when input becomes disabled.
  input.blur();

  await act(async () => {
    resolveRename({ error: "Invalid filename" });
  });
  expect(input.disabled).toBe(false);
  expect(container.querySelector(".md-file-error")?.textContent).toContain("Invalid filename");
  // Focus MUST return to the re-enabled input (not body).
  expect(document.activeElement).toBe(input);

  // Blurring an already-errored input cancels instead of re-sending the failing RPC.
  await act(async () => {
    input.blur();
  });
  expect(renameAttempts).toBe(1);
  expect(container.querySelector(".md-file-input")).toBeNull();

  // Reopen rename and press Escape -> closes input and restores focus to the file button.
  await act(async () => {
    container!.querySelector<HTMLButtonElement>(".md-file-button")!.click();
  });
  const input2 = container.querySelector<HTMLInputElement>(".md-file-input")!;
  expect(document.activeElement).toBe(input2);
  const esc = new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true });
  await act(async () => {
    input2.dispatchEvent(esc);
  });
  expect(esc.defaultPrevented).toBe(true);
  expect(container.querySelector(".md-file-input")).toBeNull();
  expect(document.activeElement).toBe(container.querySelector(".md-file-button"));
});
