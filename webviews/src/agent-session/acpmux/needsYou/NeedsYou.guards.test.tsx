import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import type { NeedsYouItem } from "./model";
import { NeedsYouPanel, type NeedsYouActions } from "./NeedsYou";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

class FakeResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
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
    ResizeObserver: FakeResizeObserver,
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

describe("NeedsYou async lifecycle guards", () => {
  test("deduplicates same-tick answer & side-question submits and clears SideQuestion askBusy on success", async () => {
    const answered: string[] = [];
    const asked: string[] = [];
    let rejectAnswer!: (err: Error) => void;
    let resolveAsk!: () => void;

    const item: NeedsYouItem = {
      id: "ask-1",
      kind: "approval",
      sessionId: "chat-1",
      who: { name: "Claude", chief: false },
      ask: "Run git status?",
      answers: [{ id: "allow", label: "Allow", tone: "allow" }],
    };

    const actions: NeedsYouActions = {
      answer: (_item, choice) => {
        answered.push(choice.id);
        return new Promise<void>((_resolve, reject) => {
          rejectAnswer = reject;
        });
      },
      goTo: () => {},
      ask: (_item, prompt) => {
        asked.push(prompt);
        return new Promise<void>((resolve) => {
          resolveAsk = resolve;
        });
      },
    };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <NeedsYouPanel items={[item]} actions={actions} />
        </StrictMode>,
      );
    });

    // Same-tick double click on Allow calls actions.answer only once
    const allowBtn = container.querySelector<HTMLButtonElement>(".acpmux-needs-you-answer")!;
    expect(allowBtn).not.toBeNull();
    await act(async () => {
      allowBtn.click();
      allowBtn.click();
    });
    expect(answered).toEqual(["allow"]);
    expect(allowBtn.disabled).toBe(true);

    // Rejection releases disabled state so user can retry
    await act(async () => {
      rejectAnswer(new Error("refused"));
      await Promise.resolve();
    });
    expect(allowBtn.disabled).toBe(false);

    // Open "Ask about this", double-submit fires ask once, and success clears askBusy so reopening is not stuck
    const askToggle = container.querySelector<HTMLButtonElement>(".acpmux-needs-you-ask-about")!;
    await act(async () => {
      askToggle.click();
    });
    const sideForm = container.querySelector<HTMLFormElement>(".acpmux-needs-you-side-form")!;
    expect(sideForm).not.toBeNull();
    await act(async () => {
      sideForm.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
      sideForm.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
    });
    expect(asked).toHaveLength(1);

    await act(async () => {
      resolveAsk();
      await Promise.resolve();
    });

    // Reopen "Ask about this" and verify submit button is NOT stuck busy/disabled
    await act(async () => {
      askToggle.click();
    });
    const reopenedSend = container.querySelector<HTMLButtonElement>(".acpmux-needs-you-side-send")!;
    expect(reopenedSend).not.toBeNull();
    expect(reopenedSend.disabled).toBe(false);

    // Close "Ask about this" while a request is still in-flight, settle it while closed, then reopen:
    // RowMemory must still have cleared askBusy so the reopened submit button is enabled.
    const sideForm2 = container.querySelector<HTMLFormElement>(".acpmux-needs-you-side-form")!;
    await act(async () => {
      sideForm2.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
    });
    expect(asked).toHaveLength(2);
    await act(async () => {
      askToggle.click(); // unmount SideQuestion while request is still in-flight
    });
    expect(container.querySelector(".acpmux-needs-you-side-form")).toBeNull();
    await act(async () => {
      resolveAsk();
      await Promise.resolve();
    });
    await act(async () => {
      askToggle.click(); // reopen SideQuestion
    });
    const reopenedAfterClose = container.querySelector<HTMLButtonElement>(".acpmux-needs-you-side-send")!;
    expect(reopenedAfterClose).not.toBeNull();
    expect(reopenedAfterClose.disabled).toBe(false);
  });
});
