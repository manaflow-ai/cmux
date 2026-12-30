// l10n-allow-file: test fixture titles, logins and branch names, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";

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

function makePr(number: number, headRef: string) {
  return {
    url: `https://github.com/manaflow-ai/cmux/pull/${number}`,
    number,
    title: `Branch copy guards #${number}`,
    state: "open",
    author: "tester",
    updatedAt: new Date().toISOString(),
    baseRef: "feat-cmux-next",
    headRef,
    additions: 10,
    deletions: 2,
    changedFiles: 1,
  };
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
    MutationObserver: win.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    localStorage: win.localStorage,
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
  const { setChipHost } = await import("./host");
  setChipHost(undefined);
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

describe("PullRequestCardBody branch copy guards", () => {
  test("resets copied feedback when headRef changes and drops stale copy completions", async () => {
    const { UiProvider } = await import("../../../ui/UiProvider");
    const { setChipHost } = await import("./host");
    const { resetPullRequestStore } = await import("./pullRequestStore");
    const { PullRequestCardBody } = await import("./PullRequestCard");
    const prA = makePr(901, "branch-a");
    const prB = makePr(902, "branch-b");
    resetPullRequestStore();
    setChipHost(async (method, params) => {
      if (method !== "pr.inspect") return undefined;
      const url = (params as { url?: string } | undefined)?.url;
      const pullRequest = url === prB.url ? prB : prA;
      return { pullRequest, fetchedAt: Date.now() / 1000 };
    });

    const pending = deferred<void>();
    const origClipboard = Object.getOwnPropertyDescriptor(navigator, "clipboard");
    const origExec = (document as unknown as { execCommand?: (cmd: string) => boolean }).execCommand;
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText: () => pending.promise },
    });
    (document as unknown as { execCommand: (cmd: string) => boolean }).execCommand = () => false;

    try {
      container = document.createElement("div");
      document.body.append(container);
      root = createRoot(container);

      await act(async () => {
        root?.render(
          <UiProvider container={container!}>
            <PullRequestCardBody url={prA.url} known={{ repo: "manaflow-ai/cmux", number: prA.number }} open />
          </UiProvider>,
        );
      });
      await act(async () => {
        await new Promise((resolve) => setTimeout(resolve, 0));
      });

      const branchButton = () => container?.querySelector(".acpmux-pr-card__branches") as HTMLButtonElement;
      expect(branchButton()).toBeTruthy();

      await act(async () => {
        branchButton().click();
      });

      // Switch to a different PR/branch while branch-a copy is still pending.
      await act(async () => {
        root?.render(
          <UiProvider container={container!}>
            <PullRequestCardBody url={prB.url} known={{ repo: "manaflow-ai/cmux", number: prB.number }} open />
          </UiProvider>,
        );
      });
      await act(async () => {
        await new Promise((resolve) => setTimeout(resolve, 0));
      });

      await act(async () => {
        pending.resolve();
        await Promise.resolve();
        await Promise.resolve();
      });

      expect(branchButton().textContent).toContain("branch-b");
      expect(branchButton().getAttribute("data-copied")).toBeNull();
    } finally {
      if (origClipboard) Object.defineProperty(navigator, "clipboard", origClipboard);
      else delete (navigator as unknown as { clipboard?: unknown }).clipboard;
      (document as unknown as { execCommand?: (cmd: string) => boolean }).execCommand = origExec;
    }
  });

  test("handles clipboard synchronous throw cleanly without leaving data-copied stuck", async () => {
    const { UiProvider } = await import("../../../ui/UiProvider");
    const { setChipHost } = await import("./host");
    const { resetPullRequestStore } = await import("./pullRequestStore");
    const { PullRequestCardBody } = await import("./PullRequestCard");
    const pr = makePr(903, "branch-err");
    resetPullRequestStore();
    setChipHost(async (method) =>
      method === "pr.inspect" ? { pullRequest: pr, fetchedAt: Date.now() / 1000 } : undefined,
    );

    const origClipboard = Object.getOwnPropertyDescriptor(navigator, "clipboard");
    const origExec = (document as unknown as { execCommand?: (cmd: string) => boolean }).execCommand;
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value: {
        writeText: () => {
          throw new Error("clipboard denied");
        },
      },
    });
    (document as unknown as { execCommand: (cmd: string) => boolean }).execCommand = () => false;

    try {
      container = document.createElement("div");
      document.body.append(container);
      root = createRoot(container);

      await act(async () => {
        root?.render(
          <UiProvider container={container!}>
            <PullRequestCardBody url={pr.url} known={{ repo: "manaflow-ai/cmux", number: pr.number }} open />
          </UiProvider>,
        );
      });
      await act(async () => {
        await new Promise((resolve) => setTimeout(resolve, 0));
      });

      const button = container.querySelector(".acpmux-pr-card__branches") as HTMLButtonElement;
      expect(button).toBeTruthy();
      await act(async () => {
        button.click();
        await Promise.resolve();
        await Promise.resolve();
      });

      expect(button.getAttribute("data-copied")).toBeNull();
    } finally {
      if (origClipboard) Object.defineProperty(navigator, "clipboard", origClipboard);
      else delete (navigator as unknown as { clipboard?: unknown }).clipboard;
      (document as unknown as { execCommand?: (cmd: string) => boolean }).execCommand = origExec;
    }
  });
});
