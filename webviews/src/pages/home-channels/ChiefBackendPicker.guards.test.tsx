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
  test("prevents form submit on modified Enter without committing, skips IME, and commits on plain Enter", async () => {
    const commits: Array<[HomeChiefEngine, boolean | undefined]> = [];
    let formSubmits = 0;
    const service = {
      backends: async () => [{ id: "custom-harness", name: "Custom", models: [] }],
    } as unknown as Parameters<typeof ChiefBackendPicker>[0]["service"];
    const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <form
          onSubmit={(event) => {
            event.preventDefault();
            formSubmits += 1;
          }}
        >
          <ChiefBackendPicker
            service={service}
            strings={strings}
            engine={{ harness: "custom-harness", model: "my-model", effort: "" }}
            disabled={false}
            check={{ state: "idle" }}
            onChange={(next, commit) => commits.push([next, commit])}
            onRecheck={() => {}}
            onBrought={() => {}}
          />
          <button type="submit">Save</button>
        </form>,
      );
    });
    await act(async () => {
      await Promise.resolve();
    });

    const input = container.querySelector<HTMLInputElement>("input.ce-setting-input")!;
    expect(input).not.toBeNull();

    // IME and already-prevented Enter are left untouched and do not commit
    const composing = keyEvent("Enter", { isComposing: true });
    const legacyIme = keyEvent("Enter", { keyCode: 229 });
    const prePrevented = keyEvent("Enter");
    prePrevented.preventDefault();
    await act(async () => {
      input.dispatchEvent(prePrevented);
      input.dispatchEvent(composing);
      input.dispatchEvent(legacyIme);
    });
    expect(composing.defaultPrevented).toBe(false);
    expect(legacyIme.defaultPrevented).toBe(false);
    expect(commits).toEqual([]);

    // Modified Enter still prevents native form submit while skipping commit
    for (const init of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }, { shiftKey: true }]) {
      const ev = keyEvent("Enter", init);
      await act(async () => {
        input.dispatchEvent(ev);
      });
      expect(ev.defaultPrevented).toBe(true);
    }
    expect(commits).toEqual([]);
    expect(formSubmits).toBe(0);

    // Plain Enter prevents native form submit and commits the model input
    const plain = keyEvent("Enter");
    await act(async () => {
      input.dispatchEvent(plain);
    });
    expect(plain.defaultPrevented).toBe(true);
    expect(commits.length).toBe(1);
    expect(commits[0]?.[1]).toBe(true);
    expect(formSubmits).toBe(0);
  });
});
