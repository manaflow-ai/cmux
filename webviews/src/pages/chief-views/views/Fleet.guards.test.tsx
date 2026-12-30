import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import type { Strings } from "../../shared/i18n";
import type { ChiefViewProps } from "../registry";
import { FleetView } from "./Fleet";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function setInputValue(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
  setter?.call(input, value);
  input.dispatchEvent(new window.Event("input", { bubbles: true }));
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

describe("FleetSetup async save guards", () => {
  test("deduplicates same-tick submit and recovers busy + shows alert when onSave rejects under StrictMode", async () => {
    const savedURLs: string[] = [];
    let rejectSave!: (err: Error) => void;
    let resolveSave!: (ok: boolean) => void;
    let attempt = 0;

    const props = {
      data: {
        fleet: { status: "unavailable", configured: false },
        agents: { status: "ready", reply: { agents: [] } },
      },
      strings,
      placement: "pane",
      onSetFleetURL: (url: string) => {
        savedURLs.push(url);
        attempt += 1;
        return new Promise<boolean>((resolve, reject) => {
          if (attempt === 1) rejectSave = reject;
          else resolveSave = resolve;
        });
      },
    } as unknown as ChiefViewProps;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <FleetView {...props} />
        </StrictMode>,
      );
    });

    const input = container.querySelector<HTMLInputElement>("input[type=url]")!;
    const form = container.querySelector<HTMLFormElement>("form.cv-setup")!;
    const button = container.querySelector<HTMLButtonElement>("button[type=submit]")!;
    await act(async () => {
      setInputValue(input, "https://fleet.example.com/data.json");
    });

    await act(async () => {
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
    });
    expect(savedURLs).toEqual(["https://fleet.example.com/data.json"]);
    expect(button.disabled).toBe(true);

    await act(async () => {
      rejectSave(new Error("network failed"));
      await Promise.resolve();
    });
    expect(button.disabled).toBe(false);
    expect(container.querySelector('[role="alert"]')).not.toBeNull();

    await act(async () => {
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
    });
    expect(savedURLs).toHaveLength(2);
    await act(async () => {
      resolveSave(true);
      await Promise.resolve();
    });
    expect(button.disabled).toBe(false);
    expect(container.querySelector('[role="alert"]')).toBeNull();
  });
});
