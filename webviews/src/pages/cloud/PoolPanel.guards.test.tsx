import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { MockCloudProvider } from "./mockProvider";
import { CloudOps } from "./ops";
import { PoolPanel } from "./PoolPanel";
import { poolOf, type PoolStanding } from "./pool";
import { CloudStore, type CloudState } from "./store";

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

function setInputValue(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
  setter?.call(input, value);
  input.dispatchEvent(new window.Event("input", { bubbles: true }));
}

const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };
const pool: PoolStanding = {
  included_minutes: 9000,
  used_minutes: 1000,
  percent: 11,
  warning: null,
  overage_minutes: 0,
  overage_usd: 0,
  spend_limit_usd: 20,
  may_run: true,
};
const state = { spendLimit: undefined } as unknown as CloudState;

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

describe("PoolPanel spend-limit save & keyboard guards", () => {
  test("ignores IME/modified Enter, deduplicates same-tick saves, preserves draft on failure, and clears on success under StrictMode", async () => {
    const calls: number[] = [];
    let resolveSave!: (ok: boolean) => void;
    const store = {
      setSpendLimit: (usd: number) => {
        calls.push(usd);
        return new Promise<boolean>((resolve) => {
          resolveSave = resolve;
        });
      },
    } as unknown as CloudStore;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <PoolPanel store={store} state={state} pool={pool} planId="next_max" strings={strings} />
        </StrictMode>,
      );
    });

    const input = container.querySelector<HTMLInputElement>(".cloud-pool-input")!;
    const button = container.querySelector<HTMLButtonElement>(".cloud-pool-save")!;
    await act(async () => {
      setInputValue(input, "75");
    });
    expect(input.value).toBe("75");

    // IME, modified, and defaultPrevented Enter must not save
    await act(async () => {
      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      input.dispatchEvent(prevented);
      input.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      input.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      input.dispatchEvent(keyEvent("Enter", { metaKey: true }));
      input.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
    });
    expect(calls).toEqual([]);

    // Same-tick double submit (Enter + click) fires once
    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
      button.click();
    });
    expect(calls).toEqual([75]);

    // Failed/cancelled save preserves the user\x27s edited draft ("75") and allows retry
    await act(async () => {
      resolveSave(false);
      await Promise.resolve();
    });
    expect(input.value).toBe("75");

    // Retry succeeds and clears draft back to pool.spend_limit_usd ("20")
    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
    });
    expect(calls).toEqual([75, 75]);
    await act(async () => {
      resolveSave(true);
      await Promise.resolve();
    });
    expect(input.value).toBe("20");
  });

  test("CloudStore.setSpendLimit returns false when post-save plan refresh fails so PoolPanel keeps the draft", async () => {
    let failPlanRead = false;
    class SpendLimitProvider extends MockCloudProvider {
      constructor() {
        super({ signedIn: true, unsupported: [] });
        this.pool = { ...pool };
      }
      override async call<R>(op: string, params: unknown): Promise<R> {
        if (op === CloudOps.planGet && failPlanRead) {
          throw new Error("plan refresh failed");
        }
        return super.call<R>(op, params);
      }
    }

    const store = new CloudStore(new SpendLimitProvider());
    await store.start();
    expect(poolOf(store.getSnapshot().plan)?.spend_limit_usd).toBe(20);

    try {
      failPlanRead = true;
      expect(await store.setSpendLimit(75)).toBe(false);
      expect(poolOf(store.getSnapshot().plan)?.spend_limit_usd).toBe(20);

      failPlanRead = false;
      expect(await store.setSpendLimit(75)).toBe(true);
      expect(poolOf(store.getSnapshot().plan)?.spend_limit_usd).toBe(75);
    } finally {
      store.stop();
    }
  });
});
