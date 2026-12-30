import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import type { SendTargets } from "./sendTargets";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

const LABELS = {
  send: "Send",
  sendTo: "Send to",
  count: (n: number) => `${n} annotation${n === 1 ? "" : "s"}`,
  move: "Move dock",
  failed: "Send failed",
};

const TARGETS: SendTargets = {
  auto: "p1",
  targets: [{ id: "p1", name: "Main Chat", kind: "chat" }],
} as unknown as SendTargets;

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
    PointerEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0) as unknown as number,
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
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

describe("ViewerSendDock re-entrancy, sync-throw, and drag-blur guards", () => {
  test("prevents same-tick double send, recovers from sync throw, and cancels grip drag on window blur", async () => {
    const { ViewerSendDock } = await import("./ViewerSendDock");
    const first = deferred<boolean>();
    let sendCalls = 0;
    let shouldThrow = false;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <ViewerSendDock
          count={2}
          labels={LABELS}
          loadTargets={async () => TARGETS}
          send={() => {
            sendCalls += 1;
            if (shouldThrow) throw new Error("bridge offline");
            return first.promise;
          }}
        />,
      );
      await Promise.resolve();
    });

    const sendButton = () =>
      Array.from(container?.querySelectorAll("button") ?? []).find((btn) =>
        btn.textContent?.includes("Send"),
      ) as HTMLButtonElement;
    expect(sendButton()).toBeTruthy();

    // Same-tick double click fires send() only once.
    await act(async () => {
      sendButton().click();
      sendButton().click();
    });
    expect(sendCalls).toBe(1);

    await act(async () => {
      first.resolve(true);
      await Promise.resolve();
    });

    // Synchronous throw resets sending and shows failure tooltip instead of locking stuck.
    shouldThrow = true;
    await act(async () => {
      sendButton().click();
      await Promise.resolve();
    });
    expect(sendCalls).toBe(2);
    expect(sendButton().disabled).toBe(false);
    expect(container.querySelector(".cv-send-dock__failed")?.textContent).toBe("Send failed");

    // Drag grip then blur window: subsequent pointermove must not move dock.
    const grip = container.querySelector('button[aria-label="Move dock"]') as HTMLButtonElement;
    expect(grip).toBeTruthy();
    (grip as unknown as { setPointerCapture: (id: number) => void }).setPointerCapture = () => {};
    const dock = container.querySelector(".cv-send-dock") as HTMLDivElement;
    await act(async () => {
      grip.dispatchEvent(new window.MouseEvent("pointerdown", { button: 0, clientX: 20, clientY: 20, bubbles: true }));
      window.dispatchEvent(new window.Event("blur"));
      grip.dispatchEvent(new window.MouseEvent("pointermove", { clientX: 160, clientY: 160, bubbles: true }));
    });
    expect(dock.getAttribute("data-moved")).toBeNull();
  });
});
