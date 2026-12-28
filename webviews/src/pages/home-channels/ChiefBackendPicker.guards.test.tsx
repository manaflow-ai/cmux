import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { ChiefBackendPicker } from "./ChiefBackendPicker";
import type { HomeChiefEngine } from "./types";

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

describe("ChiefBackendPicker model input Enter guards", () => {
  test("ignores IME, defaultPrevented, and modified Enter; commits on plain Enter", async () => {
    const commits: Array<[HomeChiefEngine, boolean | undefined]> = [];
    const service = {
      backends: async () => [{ id: "custom-harness", name: "Custom", models: [] }],
    } as unknown as Parameters<typeof ChiefBackendPicker>[0]["service"];
    const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <ChiefBackendPicker
          service={service}
          strings={strings}
          engine={{ harness: "custom-harness", model: "my-model", effort: "" }}
          disabled={false}
          check={{ state: "idle" }}
          onChange={(next, commit) => commits.push([next, commit])}
          onRecheck={() => {}}
          onBrought={() => {}}
        />,
      );
    });
    await act(async () => {
      await Promise.resolve();
    });

    const input = container.querySelector<HTMLInputElement>("input.ce-setting-input")!;
    expect(input).not.toBeNull();

    await act(async () => {
      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      input.dispatchEvent(prevented);
      input.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      input.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      input.dispatchEvent(keyEvent("Enter", { metaKey: true }));
      input.dispatchEvent(keyEvent("Enter", { ctrlKey: true }));
      input.dispatchEvent(keyEvent("Enter", { altKey: true }));
      input.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
    });
    expect(commits).toEqual([]);

    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
    });
    expect(commits.length).toBe(1);
    expect(commits[0]?.[1]).toBe(true);
  });
});
