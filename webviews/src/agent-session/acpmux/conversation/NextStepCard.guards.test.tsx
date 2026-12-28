import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { StrictMode, act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { dispatchCustomizeRun, setCustomizeRunner, type RunResult } from "./customizeRun";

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

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/", pretendToBeVisual: true });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0) as unknown as number,
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  setCustomizeRunner(undefined);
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

describe("NextStepCard keyboard & share guards", () => {
  test("ignores IME (isComposing / keyCode 229) and defaultPrevented digit keys; activates on plain digit", async () => {
    const { NextStepCard } = await import("./NextStepCard");
    const answered: string[] = [];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <NextStepCard
          ask={{
            tag: "",
            question: "Pick a step",
            rest: "",
            options: [{ label: "Ship it" }, { label: "Wait" }],
          }}
          onAnswer={(label) => {
            answered.push(label);
            return Promise.resolve();
          }}
        />,
      );
    });

    const card = container.querySelector("fieldset.acpmux-next-step") as HTMLFieldSetElement;
    expect(card).toBeTruthy();

    await act(async () => {
      card.dispatchEvent(keyEvent("1", { isComposing: true }));
      card.dispatchEvent(keyEvent("1", { keyCode: 229 }));
      card.dispatchEvent(keyEvent("1", { metaKey: true }));
      card.dispatchEvent(keyEvent("1", { shiftKey: true }));
      const prevented = keyEvent("1");
      prevented.preventDefault();
      card.dispatchEvent(prevented);
    });
    expect(answered).toEqual([]);

    await act(async () => {
      card.dispatchEvent(keyEvent("1"));
    });
    expect(answered).toEqual(["> Pick a step\n\nShip it"]);
  });

  test("StrictMode Share prevents same-tick double click, recovers from failure on retry, and drops post-unmount completion", async () => {
    const { NextStepCard } = await import("./NextStepCard");
    const first = deferred<RunResult>();
    const second = deferred<RunResult>();
    const third = deferred<RunResult>();
    let shareCalls = 0;
    let clipboardWrites = 0;
    const origClipboard = Object.getOwnPropertyDescriptor(navigator, "clipboard");
    const origExec = (document as unknown as { execCommand?: (cmd: string) => boolean }).execCommand;
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value: {
        writeText: async () => {
          clipboardWrites += 1;
        },
      },
    });
    (document as unknown as { execCommand: (cmd: string) => boolean }).execCommand = () => false;

    try {
      setCustomizeRunner({
        available: () => true,
        run: () => {
          shareCalls += 1;
          if (shareCalls === 1) return first.promise;
          if (shareCalls === 2) return second.promise;
          return third.promise;
        },
      });
      const key = "next-step-share-guard-key";
      dispatchCustomizeRun(key, { type: "start", run: { customize: "try", target: "my-profile" } });
      dispatchCustomizeRun(key, { type: "done", run: { customize: "try", target: "my-profile" }, ok: true });

      container = document.createElement("div");
      document.body.append(container);
      root = createRoot(container);

      await act(async () => {
        root?.render(
          <StrictMode>
            <NextStepCard
              answerKey={key}
              ask={{
                tag: "",
                question: "Try customization?",
                rest: "",
                options: [{ label: "Try", run: { customize: "try", target: "my-profile" } }],
              }}
              onAnswer={() => Promise.resolve()}
            />
          </StrictMode>,
        );
      });

      const shareButton = () =>
        Array.from(container?.querySelectorAll("button.acpmux-next-step__answer") ?? []).find((btn) =>
          btn.textContent?.toLowerCase().includes("share"),
        ) as HTMLButtonElement;
      expect(shareButton()).toBeTruthy();

      // Same-tick double click fires only once.
      await act(async () => {
        shareButton().click();
        shareButton().click();
      });
      expect(shareCalls).toBe(1);

      // Failure clears sharing state so retry can proceed.
      await act(async () => {
        first.reject(new Error("daemon unavailable"));
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(container.querySelector("output[aria-busy]")).toBeNull();

      // Retry succeeds and copies share line.
      await act(async () => {
        shareButton().click();
      });
      expect(shareCalls).toBe(2);
      await act(async () => {
        second.resolve({ ok: true, line: "cmux try my-profile", output: "" });
        await Promise.resolve();
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(clipboardWrites).toBe(1);
      expect(container.querySelector("code")?.textContent).toBe("cmux try my-profile");

      // Unmount while share is in flight: late completion must not touch clipboard.
      await act(async () => {
        shareButton().click();
      });
      expect(shareCalls).toBe(3);
      await act(async () => {
        root?.unmount();
        root = null;
      });
      await act(async () => {
        third.resolve({ ok: true, line: "cmux try stale-profile", output: "" });
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(clipboardWrites).toBe(1);
    } finally {
      if (origClipboard) Object.defineProperty(navigator, "clipboard", origClipboard);
      else delete (navigator as unknown as { clipboard?: unknown }).clipboard;
      (document as unknown as { execCommand?: (cmd: string) => boolean }).execCommand = origExec;
    }
  });
});

describe("NextStepCard Other input defaultPrevented guard", () => {
  test("ignores defaultPrevented Enter on the Other text input; sends on plain Enter", async () => {
    const { NextStepCard } = await import("./NextStepCard");
    const answered: string[] = [];
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <NextStepCard
          ask={{
            tag: "",
            question: "Pick a step",
            rest: "",
            options: [{ label: "Ship it" }],
          }}
          onAnswer={(label) => {
            answered.push(label);
            return Promise.resolve();
          }}
        />,
      );
    });

    const input = container.querySelector<HTMLInputElement>("input[type='text']")!;
    expect(input).toBeTruthy();
    await act(async () => {
      const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
      setter?.call(input, "Custom reply");
      input.dispatchEvent(new window.Event("input", { bubbles: true }));
    });

    await act(async () => {
      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      input.dispatchEvent(prevented);
    });
    expect(answered).toEqual([]);

    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
    });
    expect(answered).toEqual(["> Pick a step\n\nCustom reply"]);
  });
});
