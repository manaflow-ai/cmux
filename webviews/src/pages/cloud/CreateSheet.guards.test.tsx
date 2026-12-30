import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { UiProvider } from "../../ui/UiProvider";
import type { Strings } from "../shared/i18n";
import { CreateSheet } from "./CreateSheet";
import type { CloudState, CloudStore, CreateDraft } from "./store";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) Object.defineProperty(event, "keyCode", { value: init.keyCode });
  return event;
}

const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    MouseEvent: win.MouseEvent,
    PointerEvent: win.MouseEvent,
    FocusEvent: win.FocusEvent,
    MutationObserver: win.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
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

describe("CreateSheet keyboard guards", () => {
  test("ignores Shift/IME/defaultPrevented Enter and Escape; submits on plain Enter and closes on plain Escape", async () => {
    let closed = 0;
    let submitted = 0;
    const store = {
      closeCreate: () => {
        closed += 1;
      },
      submitCreate: async () => {
        submitted += 1;
      },
      setCreateField: () => {},
      retrySnapshots: () => {},
    } as unknown as CloudStore;
    const state = {
      plan: {
        usage: { active: 0 },
        limits: { max_active: 5, memory_options_mb: [4096, 8192], locked_memory_options_mb: [] },
      },
    } as unknown as CloudState;
    const draft = {
      name: "box",
      memoryMb: 4096,
      source: "base",
      snapshots: [],
      snapshotsLoading: false,
      snapshotsFailed: false,
      submitting: false,
    } as unknown as CreateDraft;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <UiProvider container={container!}>
          <CreateSheet store={store} state={state} draft={draft} strings={strings} />
        </UiProvider>,
      );
    });

    const input = document.querySelector<HTMLInputElement>("input.cloud-create-name");
    expect(input).not.toBeNull();

    await act(async () => {
      input?.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      input?.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      input?.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      input?.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      input?.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      input?.dispatchEvent(prevented);
    });
    expect(submitted).toBe(0);
    expect(closed).toBe(0);

    await act(async () => {
      input?.dispatchEvent(keyEvent("Enter"));
    });
    expect(submitted).toBe(1);

    await act(async () => {
      input?.dispatchEvent(keyEvent("Escape"));
    });
    expect(closed).toBe(1);
  });
});
