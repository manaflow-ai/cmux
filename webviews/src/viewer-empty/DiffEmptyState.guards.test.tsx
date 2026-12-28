import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import type { DiffViewerLabelResolver } from "../labels";
import type { Strings } from "../pages/shared/i18n";
import type { PageClient } from "../pages/shared/pageClient";
import { DiffEmptyState } from "./DiffEmptyState";
import { DIFF_CHOOSE_FOLDER_OP, DIFF_OPEN_OP, DIFF_RECENTS_OP } from "./ops";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };
const label: DiffViewerLabelResolver = (key) => key;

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

describe("DiffEmptyState async lifecycle guards", () => {
  test("deduplicates chooseFolder and open, clears busy after open resolves, and ignores post-unmount open", async () => {
    const calls: string[] = [];
    const opened: unknown[] = [];
    let resolveChoose!: (value: unknown) => void;
    let resolveOpen!: (value: unknown) => void;
    const client = {
      call: (op: string) => {
        calls.push(op);
        if (op === DIFF_RECENTS_OP) return Promise.resolve({ items: [] });
        if (op === DIFF_CHOOSE_FOLDER_OP) {
          return new Promise((resolve) => {
            resolveChoose = resolve;
          });
        }
        if (op === DIFF_OPEN_OP) {
          return new Promise((resolve) => {
            resolveOpen = resolve;
          });
        }
        return Promise.resolve(null);
      },
    } as unknown as PageClient;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <DiffEmptyState client={client} strings={strings} label={label} onOpened={(c) => opened.push(c)} />
        </StrictMode>,
      );
    });
    await act(async () => {
      await Promise.resolve();
    });

    const chooseBtn = container.querySelector<HTMLButtonElement>(".ve-button-primary")!;
    await act(async () => {
      chooseBtn.click();
      chooseBtn.click();
    });
    expect(calls.filter((op) => op === DIFF_CHOOSE_FOLDER_OP)).toHaveLength(1);

    await act(async () => {
      resolveChoose({ path: "/tmp/demo-repo" });
      await Promise.resolve();
    });

    const openBtn = container.querySelector<HTMLButtonElement>(".ve-step .ve-button-primary")!;
    await act(async () => {
      openBtn.click();
      openBtn.click();
    });
    expect(calls.filter((op) => op === DIFF_OPEN_OP)).toHaveLength(1);
    expect(openBtn.disabled).toBe(true);

    await act(async () => {
      resolveOpen({ repo: "/tmp/demo-repo" });
      await Promise.resolve();
    });
    expect(opened).toEqual([{ repo: "/tmp/demo-repo" }]);
    expect(openBtn.disabled).toBe(false);

    await act(async () => {
      openBtn.click();
    });
    await act(async () => {
      root?.unmount();
    });
    root = null;
    await act(async () => {
      resolveOpen({ repo: "/tmp/stale-repo" });
      await Promise.resolve();
    });
    expect(opened).toEqual([{ repo: "/tmp/demo-repo" }]);
  });
});
