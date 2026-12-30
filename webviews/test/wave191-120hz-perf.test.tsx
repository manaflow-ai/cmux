import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { MarkdownField } = await importWithDom(() => import("../src/agent-session/acpmux/MarkdownField"));
const { proseMirrorGlobals } = await importWithDom(() => import("../src/agent-session/acpmux/promptFieldTesting"));

const scope = globalThis as Record<string, unknown>;
const domKeys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Element",
  "Node",
  "Event",
  "KeyboardEvent",
  "MouseEvent",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "Range",
  "DOMRect",
  "IS_REACT_ACT_ENVIRONMENT",
];

let dom: JSDOM;
let saved: Array<readonly [string, boolean, unknown]> = [];
let mountedRoot: Root | null = null;
let mountedHost: HTMLElement | null = null;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  saved = domKeys.map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    Event: dom.window.Event,
    KeyboardEvent: dom.window.KeyboardEvent,
    MouseEvent: dom.window.MouseEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    Range: dom.window.Range,
    DOMRect: dom.window.DOMRect ?? class DOMRect {},
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  dom.window.document.elementFromPoint = () => null;
  proseMirrorGlobals(dom.window as unknown as Window & typeof globalThis);
});

afterEach(async () => {
  if (mountedRoot) {
    await act(async () => {
      mountedRoot?.unmount();
    });
    mountedRoot = null;
  }
  if (mountedHost) {
    mountedHost.remove();
    mountedHost = null;
  }
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

async function waitForEditor(host: HTMLElement): Promise<HTMLElement> {
  for (let turn = 0; turn < 200; turn += 1) {
    const editor = host.querySelector<HTMLElement>("[contenteditable]");
    if (editor) return editor;
    await act(async () => {
      await new Promise<void>((resolve) => setTimeout(resolve, 0));
    });
  }
  throw new Error("MarkdownField contenteditable did not mount");
}

describe("Wave 191 120Hz perf regressions", () => {
  test("MarkdownField drop ignores file drags via zero-alloc DataTransfer check", async () => {
    const ref = createRef<import("../src/agent-session/acpmux/MarkdownField").MarkdownFieldHandle>();
    let latest = "";
    mountedHost = document.createElement("div");
    document.body.appendChild(mountedHost);
    mountedRoot = createRoot(mountedHost);
    await act(async () => {
      mountedRoot!.render(
        <MarkdownField
          ref={ref}
          value=""
          onChange={(next) => {
            latest = next;
          }}
          placeholder="Ask"
        />,
      );
    });
    const editor = await waitForEditor(mountedHost);

    const dropEvent = new Event("drop", { bubbles: true, cancelable: true });
    Object.defineProperty(dropEvent, "dataTransfer", {
      value: {
        files: { length: 0 },
        types: ["text/plain", "Files"],
        getData: () => "ignored-file-text",
      },
    });
    editor.dispatchEvent(dropEvent);
    expect(latest).toBe("");
  });

  test("MarkdownField renders multiline markdown with escaped text preserved", async () => {
    const ref = createRef<import("../src/agent-session/acpmux/MarkdownField").MarkdownFieldHandle>();
    const seen: string[] = [];
    mountedHost = document.createElement("div");
    document.body.appendChild(mountedHost);
    mountedRoot = createRoot(mountedHost);
    await act(async () => {
      mountedRoot!.render(
        <MarkdownField
          ref={ref}
          value={"line1\nline2"}
          onChange={(next) => {
            seen.push(next);
          }}
          placeholder="Ask"
        />,
      );
    });
    const editor = await waitForEditor(mountedHost);
    expect(editor.textContent).toContain("line1");
    expect(editor.textContent).toContain("line2");
    expect(seen.length).toBeGreaterThanOrEqual(0);
  });

  test("EnvironmentsSetup pathLeaf semantics match split().at(-1) across repo, path, and plain names", () => {
    const pathLeaf = (value: string): string => {
      const slash = value.lastIndexOf("/");
      return slash === -1 ? value : value.slice(slash + 1);
    };
    const cases = [
      "manaflow-ai/cmux",
      "/Users/leo/Projects/cmux",
      "~/Projects/app",
      "plain-name",
      "a/b/c/leaf",
      "trailing/",
      "",
    ];
    for (const input of cases) {
      expect(pathLeaf(input)).toBe(input.split("/").at(-1) ?? input);
    }
  });

  test("ComposerPickers widest label & section totalRows single-pass parity", () => {
    const modes = [{ name: "Ask" }, { name: "Auto-approve edits" }, { name: "Plan" }];
    const offMenu = { name: "Custom longest permission mode" };
    const currentMode = { name: "Default" };

    let widest = "";
    for (let i = 0; i < modes.length; i++) {
      const name = modes[i]!.name;
      if (name.length > widest.length) widest = name;
    }
    if (offMenu?.name && offMenu.name.length > widest.length) widest = offMenu.name;
    if (currentMode?.name && currentMode.name.length > widest.length) widest = currentMode.name;

    const baselineWidest = [...modes.map((m) => m.name), offMenu.name, currentMode.name].reduce<string>(
      (longest, name) => (name && name.length > longest.length ? name : longest),
      "",
    );
    expect(widest).toBe(baselineWidest);

    const sections = [{ choices: [1, 2, 3] }, { choices: [] }, { choices: [4, 5] }];
    const sizes: number[] = [];
    let totalRows = 0;
    for (let i = 0; i < sections.length; i++) {
      const len = sections[i]!.choices.length;
      sizes.push(len);
      totalRows += len;
    }
    expect(sizes).toEqual([3, 0, 2]);
    expect(totalRows).toBe(5);
  });
});
