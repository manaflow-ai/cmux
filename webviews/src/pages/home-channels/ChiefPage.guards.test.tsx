import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { ChiefPage } from "./ChiefPage";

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
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Event: win.Event,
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

describe("ChiefPage submit lifecycle guards", () => {
  test("deduplicates same-tick create submits and recovers busy state on rejection under StrictMode", async () => {
    let createCalls = 0;
    let rejectCreate!: (err: Error) => void;
    const service = {
      grants: true,
      backends: async () => [],
      checkBackend: async () => ({ ok: true }),
      create: () => {
        createCalls += 1;
        return new Promise<boolean>((_resolve, reject) => {
          rejectCreate = reject;
        });
      },
      update: async () => true,
      close: () => {},
    } as unknown as Parameters<typeof ChiefPage>[0]["service"];

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <ChiefPage service={service} strings={strings} allowChiefsTool />
        </StrictMode>,
      );
    });
    await act(async () => {
      await Promise.resolve();
    });

    const nameInput = container.querySelector<HTMLInputElement>(".ce-names input")!;
    const form = container.querySelector<HTMLFormElement>("form.ce-form")!;
    expect(nameInput).not.toBeNull();
    expect(form).not.toBeNull();

    await act(async () => {
      setInputValue(nameInput, "Ops Chief");
    });

    // Same-tick double submit calls service.create only once
    await act(async () => {
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
    });
    expect(createCalls).toBe(1);
    expect(form.getAttribute("aria-busy")).toBe("true");

    // Rejection cleanly releases busy state so user can retry
    await act(async () => {
      rejectCreate(new Error("create failed"));
      await Promise.resolve();
    });
    expect(form.getAttribute("aria-busy")).toBeNull();
  });
});
