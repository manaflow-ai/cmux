import { afterAll, afterEach, beforeAll, describe, expect, jest, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { EnvironmentScript } from "./EnvironmentFields";
import type { EnvironmentState, EnvironmentStore } from "./environmentStore";
import { L } from "./strings";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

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
    Event: win.Event,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  jest.useRealTimers();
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

describe("EnvironmentScript copy feedback guards", () => {
  test("resets copied label after timeout and when script changes, and ignores post-unmount settlement", async () => {
    jest.useFakeTimers();
    let resolveCopy!: () => void;
    const errors: string[] = [];
    Object.defineProperty(window.navigator, "clipboard", {
      configurable: true,
      value: {
        writeText: () =>
          new Promise<void>((resolve) => {
            resolveCopy = resolve;
          }),
      },
    });

    const store = {
      error: (code: string) => errors.push(code),
      setScript: () => {},
      importScript: async () => {},
    } as unknown as EnvironmentStore;

    const makeState = (script: string) =>
      ({ draft: { script }, derivedScript: undefined }) as unknown as EnvironmentState;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <EnvironmentScript state={makeState("echo hi")} store={store} strings={strings} />
        </StrictMode>,
      );
    });

    const copyBtn = container.querySelector<HTMLButtonElement>("button.env-icon")!;
    expect(copyBtn.getAttribute("aria-label")).toBe(L.envCopy);

    await act(async () => {
      copyBtn.click();
    });
    await act(async () => {
      resolveCopy();
      await Promise.resolve();
    });
    expect(copyBtn.getAttribute("aria-label")).toBe(L.envCopied);

    // Copied resets automatically after 1500ms instead of sticking permanently
    await act(async () => {
      jest.advanceTimersByTime(1600);
    });
    expect(copyBtn.getAttribute("aria-label")).toBe(L.envCopy);

    // Editing script while copied also resets copied state immediately
    await act(async () => {
      copyBtn.click();
    });
    await act(async () => {
      resolveCopy();
      await Promise.resolve();
    });
    expect(copyBtn.getAttribute("aria-label")).toBe(L.envCopied);
    await act(async () => {
      root?.render(
        <StrictMode>
          <EnvironmentScript state={makeState("echo changed")} store={store} strings={strings} />
        </StrictMode>,
      );
    });
    expect(copyBtn.getAttribute("aria-label")).toBe(L.envCopy);
    expect(errors).toEqual([]);
  });
});
