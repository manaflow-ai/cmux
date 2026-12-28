import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { AddProjectPanel } from "./AddProjectPanel";
import type { ProjectDirectoryHost } from "./projectDirectory";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 0;
    },
    cancelAnimationFrame: () => {},
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("AddProjectPanel loading and keyboard guards", () => {
  test("does not stick loading when host.list becomes undefined and guards Cmd+Enter against IME/extra modifiers", async () => {
    const picked: string[] = [];
    const listHost: ProjectDirectoryHost = {
      list: async () => ({ path: "/tmp/demo", parent: "/tmp", home: "/tmp", directories: [] }),
    };
    const noListHost: ProjectDirectoryHost = {};

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <AddProjectPanel host={listHost} onPick={(p) => picked.push(p)} onClose={() => {}} />
        </StrictMode>,
      );
    });

    // Navigate environment -> source -> directory
    const clickOption = async (index = 0) => {
      const options = [...document.body.querySelectorAll<HTMLElement>('[role="option"]')];
      expect(options[index]).toBeDefined();
      await act(async () => {
        options[index]!.click();
      });
    };
    await clickOption(0);
    await clickOption(0);
    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
    });

    const input = document.body.querySelector<HTMLInputElement>("input")!;
    expect(input).not.toBeNull();

    // IME, defaultPrevented, and extra-modifier Cmd+Enter must not pick
    await act(async () => {
      const prevented = keyEvent("Enter", { metaKey: true });
      prevented.preventDefault();
      input.dispatchEvent(prevented);
      input.dispatchEvent(keyEvent("Enter", { metaKey: true, isComposing: true }));
      input.dispatchEvent(keyEvent("Enter", { metaKey: true, keyCode: 229 }));
      input.dispatchEvent(keyEvent("Enter", { metaKey: true, shiftKey: true }));
      input.dispatchEvent(keyEvent("Enter", { metaKey: true, altKey: true }));
    });
    expect(picked).toEqual([]);

    // Plain Cmd+Enter picks the directory
    await act(async () => {
      input.dispatchEvent(keyEvent("Enter", { metaKey: true }));
    });
    expect(picked).toEqual(["/tmp/demo"]);

    // Switching to a host without list must clear loading instead of sticking
    await act(async () => {
      root?.render(
        <StrictMode>
          <AddProjectPanel host={noListHost} onPick={(p) => picked.push(p)} onClose={() => {}} />
        </StrictMode>,
      );
    });
    const status = document.body.querySelector(".acpmux-add-project-status")!;
    expect(status.textContent).not.toContain("Loading");
  });
});
