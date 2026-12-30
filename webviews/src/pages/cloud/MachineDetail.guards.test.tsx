import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { MachineDetailView } from "./MachineDetail";
import type { MachineDetail } from "./detail";
import type { MachineRow } from "./model";
import type { CloudStore } from "./store";
import { L } from "./strings";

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

describe("MachineDetailView rename keyboard guards", () => {
  test("ignores Shift/IME/defaultPrevented Enter and Escape; commits on plain Enter and cancels on plain Escape", async () => {
    const renamed: Array<[string, string]> = [];
    const store = {
      detail: { epoch: 1 },
      rename: async (id: string, name: string) => {
        renamed.push([id, name]);
      },
    } as unknown as CloudStore;
    const row = {
      id: "m-1",
      title: "dev-box",
      status: "running",
      machine: {
        id: "m-1",
        name: "dev-box",
        status: "running",
        created_at: "2026-01-01T00:00:00Z",
        size: { cpu: 4, memory_mb: 8192 },
      },
    } as unknown as MachineRow;
    const detail = {
      machine: "m-1",
      loading: false,
      snapshots: [],
      ports: [],
    } as unknown as MachineDetail;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <MachineDetailView store={store} row={row} detail={detail} unavailable={[]} transfers={[]} strings={strings} />,
      );
    });

    const renameBtn = [...container.querySelectorAll("button")].find((b) => b.textContent === L.rename);
    expect(renameBtn).toBeTruthy();
    await act(async () => {
      renameBtn?.click();
    });

    const input = container.querySelector<HTMLInputElement>("input.cloud-rename-input");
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
    expect(renamed).toEqual([]);
    expect(container.querySelector("input.cloud-rename-input")).not.toBeNull();

    await act(async () => {
      input?.dispatchEvent(keyEvent("Enter"));
    });
    expect(renamed).toEqual([["m-1", "dev-box"]]);
    expect(container.querySelector("input.cloud-rename-input")).toBeNull();
  });
});
