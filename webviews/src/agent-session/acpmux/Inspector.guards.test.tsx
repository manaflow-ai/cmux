import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { AcpmuxSnapshot } from "./model";
import type { AcpWireLog } from "./wire";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function createWire(): AcpWireLog {
  return {
    entries: () => [],
    stats: () => ({ sent: 0, received: 0, notifications: 0, errors: 0, invalid: 0 }),
    subscribe: () => () => {},
    exportJsonl: ({ sessionId }) => `{"sessionId":"${sessionId ?? ""}"}\n`,
  } as unknown as AcpWireLog;
}

function makeSnapshot(sessionId: string): AcpmuxSnapshot {
  return {
    sessionId,
    connection: "connected",
    summary: { status: "idle" },
  } as unknown as AcpmuxSnapshot;
}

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
    CustomEvent: win.CustomEvent,
    MutationObserver: win.MutationObserver,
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

describe("Inspector keyboard & async export guards", () => {
  test("ignores IME, defaultPrevented, and modified Escape; closes on plain Escape", async () => {
    const { Inspector } = await import("./Inspector");
    let closed = 0;
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <Inspector
          snapshot={makeSnapshot("s1")}
          sessionEvents={() => []}
          wire={createWire()}
          onClose={() => {
            closed += 1;
          }}
        />,
      );
    });

    await act(async () => {
      window.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      window.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      window.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      window.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      window.dispatchEvent(keyEvent("Escape", { altKey: true }));
      window.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      window.dispatchEvent(prevented);
    });
    expect(closed).toBe(0);

    await act(async () => {
      window.dispatchEvent(keyEvent("Escape"));
    });
    expect(closed).toBe(1);
  });

  test("drops stale export completions across session switches, overlapping exports, and unmount", async () => {
    const { Inspector } = await import("./Inspector");
    const first = deferred<"saved" | "cancelled" | "unavailable">();
    const second = deferred<"saved" | "cancelled" | "unavailable">();
    let calls = 0;
    let execCopyCalls = 0;
    const origExec = (document as unknown as { execCommand?: (cmd: string) => boolean }).execCommand;
    (document as unknown as { execCommand: (cmd: string) => boolean }).execCommand = () => {
      execCopyCalls += 1;
      return true;
    };

    try {
      const onExport = () => {
        calls += 1;
        return calls === 1 ? first.promise : second.promise;
      };
      container = document.createElement("div");
      document.body.append(container);
      root = createRoot(container);

      await act(async () => {
        root?.render(
          <Inspector
            snapshot={makeSnapshot("s1")}
            sessionEvents={() => []}
            wire={createWire()}
            onClose={() => {}}
            onExport={onExport}
          />,
        );
      });

      const exportButton = () =>
        Array.from(container?.querySelectorAll("button") ?? []).find((button) =>
          button.textContent?.toLowerCase().includes("export"),
        ) as HTMLButtonElement;

      // Start export #1 then export #2; #2 finishes saved, then stale #1 resolves unavailable.
      await act(async () => {
        exportButton().click();
        exportButton().click();
      });
      await act(async () => {
        second.resolve("saved");
        await Promise.resolve();
      });
      expect(container.querySelector("output")?.textContent).toBeTruthy();

      await act(async () => {
        first.resolve("unavailable");
        await Promise.resolve();
      });
      expect(execCopyCalls).toBe(0);

      // Switch session: notice clears and in-flight export for old session is ignored.
      const third = deferred<"saved" | "cancelled" | "unavailable">();
      await act(async () => {
        root?.render(
          <Inspector
            snapshot={makeSnapshot("s2")}
            sessionEvents={() => []}
            wire={createWire()}
            onClose={() => {}}
            onExport={() => third.promise}
          />,
        );
      });
      expect(container.querySelector("output")).toBeNull();

      await act(async () => {
        exportButton().click();
      });
      // Unmount while export is still pending: settling must not copy to clipboard.
      await act(async () => {
        root?.unmount();
        root = null;
      });
      await act(async () => {
        third.resolve("unavailable");
        await Promise.resolve();
      });
      expect(execCopyCalls).toBe(0);
    } finally {
      (document as unknown as { execCommand?: (cmd: string) => boolean }).execCommand = origExec;
    }
  });
});
