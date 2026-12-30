import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import type { Strings } from "../pages/shared/i18n";
import { AssetTab, type IconAssetSink } from "./AssetTab";
import type { IconValue } from "./iconValue";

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

describe("AssetTab async lifecycle and drag guards", () => {
  test("deduplicates URL submit while busy, ignores post-unmount settlement, and clears dragging on blur under StrictMode", async () => {
    const urls: string[] = [];
    const picked: IconValue[] = [];
    const pending: Array<(value: IconValue) => void> = [];
    const sink: IconAssetSink = {
      put: async () => ({ image: "sha256-put1" }),
      fromURL: (_kind, url) => {
        urls.push(url);
        return new Promise<IconValue>((resolve) => {
          pending.push(resolve);
        });
      },
    };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <AssetTab kind="image" sink={sink} strings={strings} onPicked={(v) => picked.push(v)} />
        </StrictMode>,
      );
    });

    const dropRoot = container.querySelector<HTMLDivElement>(".icon-asset")!;
    await act(async () => {
      dropRoot.dispatchEvent(new window.Event("dragover", { bubbles: true, cancelable: true }));
    });
    expect(dropRoot.getAttribute("data-dragging")).toBe("true");
    await act(async () => {
      window.dispatchEvent(new window.Event("blur"));
    });
    expect(dropRoot.getAttribute("data-dragging")).toBeNull();

    const input = container.querySelector<HTMLInputElement>("input[type=url]")!;
    const form = container.querySelector<HTMLFormElement>("form.icon-asset-url")!;
    await act(async () => {
      setInputValue(input, "https://example.com/icon.png");
    });

    await act(async () => {
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
    });
    expect(urls).toEqual(["https://example.com/icon.png"]);

    await act(async () => {
      root?.unmount();
    });
    root = null;
    await act(async () => {
      pending[0]?.({ image: "sha256-late" });
      await Promise.resolve();
    });
    expect(picked).toEqual([]);
  });
});
