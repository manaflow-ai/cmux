import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { InviteSheet, NewMessageSheet } from "./ConversationSheets";
import type { HomeSheets } from "./sheets";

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
    HTMLInputElement: win.HTMLInputElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 0;
    },
    cancelAnimationFrame: () => {},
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

describe("ConversationSheets async lifecycle guards", () => {
  test("NewMessageSheet deduplicates same-tick submits and recovers from rejection", async () => {
    const startCalls: Array<[string[], string]> = [];
    let rejectStart!: (err: Error) => void;
    const sheets = {
      directory: async () => [{ id: "u1", name: "Alice", kind: "person" as const }],
      startConversation: (picked: string[], title: string) => {
        startCalls.push([picked, title]);
        return new Promise<void>((_resolve, reject) => {
          rejectStart = reject;
        });
      },
      invite: async () => {},
      close: () => {},
    } as unknown as HomeSheets;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <NewMessageSheet sheets={sheets} strings={strings} />
        </StrictMode>,
      );
    });
    await act(async () => {
      await Promise.resolve();
    });

    const checkbox = document.body.querySelector<HTMLInputElement>('input[type="checkbox"]')!;
    expect(checkbox).not.toBeNull();
    await act(async () => {
      checkbox.click();
    });

    const form = document.body.querySelector<HTMLFormElement>("form.lg-form-frame")!;
    const submitBtn = document.body.querySelector<HTMLButtonElement>('button[type="submit"]')!;
    await act(async () => {
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
    });
    expect(startCalls).toHaveLength(1);
    expect(submitBtn.disabled).toBe(true);

    await act(async () => {
      rejectStart(new Error("start failed"));
      await Promise.resolve();
    });
    expect(submitBtn.disabled).toBe(false);
  });

  test("InviteSheet deduplicates same-tick submits and exits loading if directory rejects", async () => {
    const inviteCalls: Array<[string, string[]]> = [];
    let rejectInvite!: (err: Error) => void;
    let shouldFailDir = true;
    const sheets = {
      directory: () =>
        shouldFailDir
          ? Promise.reject(new Error("offline"))
          : Promise.resolve([{ id: "u2", name: "Bob", kind: "person" as const }]),
      invite: (conversation: string, picked: string[]) => {
        inviteCalls.push([conversation, picked]);
        return new Promise<void>((_resolve, reject) => {
          rejectInvite = reject;
        });
      },
      close: () => {},
    } as unknown as HomeSheets;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <InviteSheet sheets={sheets} strings={strings} conversation="c1" name="General" members={[]} />
        </StrictMode>,
      );
    });
    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(document.body.textContent).not.toContain("sheet.people.loading");

    shouldFailDir = false;
    await act(async () => {
      root?.unmount();
    });
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <InviteSheet sheets={sheets} strings={strings} conversation="c1" name="General" members={[]} />
        </StrictMode>,
      );
    });
    await act(async () => {
      await Promise.resolve();
    });
    const checkbox = document.body.querySelector<HTMLInputElement>('input[type="checkbox"]')!;
    await act(async () => {
      checkbox.click();
    });
    const form = document.body.querySelector<HTMLFormElement>("form.lg-form-frame")!;
    const submitBtn = document.body.querySelector<HTMLButtonElement>('button[type="submit"]')!;
    await act(async () => {
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
    });
    expect(inviteCalls).toEqual([["c1", ["u2"]]]);
    expect(submitBtn.disabled).toBe(true);

    await act(async () => {
      rejectInvite(new Error("invite failed"));
      await Promise.resolve();
    });
    expect(submitBtn.disabled).toBe(false);
  });
});
