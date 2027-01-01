import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const virtualConsole = new VirtualConsole();
virtualConsole.on("jsdomError", () => {});
const dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
  url: "http://localhost/",
  virtualConsole,
});
const scope = globalThis as unknown as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "HTMLElement",
  "HTMLDivElement",
  "SVGElement",
  "Element",
  "Node",
  "Event",
  "CustomEvent",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);

let nextRafId = 1;
const rafQueue = new Map<number, FrameRequestCallback>();
let rafScheduleCount = 0;

function runNextRafFrame() {
  const pending = Array.from(rafQueue.entries());
  rafQueue.clear();
  for (const [, cb] of pending) {
    cb(Date.now());
  }
}

class NoopResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

Object.defineProperty(scope, "window", { configurable: true, writable: true, value: dom.window });
Object.defineProperty(scope, "document", { configurable: true, writable: true, value: dom.window.document });
Object.defineProperty(scope, "HTMLElement", { configurable: true, writable: true, value: dom.window.HTMLElement });
Object.defineProperty(scope, "HTMLDivElement", {
  configurable: true,
  writable: true,
  value: dom.window.HTMLDivElement,
});
Object.defineProperty(scope, "SVGElement", { configurable: true, writable: true, value: dom.window.SVGElement });
Object.defineProperty(scope, "Element", { configurable: true, writable: true, value: dom.window.Element });
Object.defineProperty(scope, "Node", { configurable: true, writable: true, value: dom.window.Node });
Object.defineProperty(scope, "Event", { configurable: true, writable: true, value: dom.window.Event });
Object.defineProperty(scope, "CustomEvent", { configurable: true, writable: true, value: dom.window.CustomEvent });
Object.defineProperty(scope, "MutationObserver", {
  configurable: true,
  writable: true,
  value: dom.window.MutationObserver,
});
Object.defineProperty(scope, "ResizeObserver", { configurable: true, writable: true, value: NoopResizeObserver });
Object.defineProperty(scope, "getComputedStyle", {
  configurable: true,
  writable: true,
  value: dom.window.getComputedStyle.bind(dom.window),
});
Object.defineProperty(scope, "requestAnimationFrame", {
  configurable: true,
  writable: true,
  value: (cb: FrameRequestCallback) => {
    rafScheduleCount += 1;
    const id = nextRafId++;
    rafQueue.set(id, cb);
    return id;
  },
});
Object.defineProperty(scope, "cancelAnimationFrame", {
  configurable: true,
  writable: true,
  value: (id: number) => {
    rafQueue.delete(id);
  },
});
Object.defineProperty(dom.window.navigator, "clipboard", {
  configurable: true,
  value: { writeText: async () => {} },
});
Object.defineProperty(scope, "navigator", { configurable: true, writable: true, value: dom.window.navigator });
Object.defineProperty(scope, "IS_REACT_ACT_ENVIRONMENT", { configurable: true, writable: true, value: true });

function setPageHidden(hidden: boolean) {
  if (hidden) {
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  } else {
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  }
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

const { Listbox } = await import("../src/ui/Listbox");
const { GitHubPage } = await import("../src/pages/github/GitHubPage");
const { CustomizeBar } = await import("../src/agent-session/acpmux/customizeBar/CustomizeBar");
const { ArtifactPanel } = await import("../src/agent-session/acpmux/conversation/ArtifactPanel");
const { QueuedMessageCard } = await import("../src/agent-session/acpmux/conversation/QueuedMessageCard");
const { TurnActionsContext } = await import("../src/agent-session/acpmux/conversation/turnActions");
const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");
const { resetPullRequestStore } = await import("../src/agent-session/acpmux/chips/pullRequestStore");
const { PullRequestCardBody } = await import("../src/agent-session/acpmux/chips/PullRequestCard");
const { BackgroundTaskOutputView } =
  await import("../src/agent-session/acpmux/backgroundTasks/BackgroundTaskOutputView");

let activeRoot: Root | null = null;

afterEach(() => {
  if (activeRoot) {
    act(() => {
      activeRoot!.unmount();
    });
    activeRoot = null;
  }
  rafQueue.clear();
  rafScheduleCount = 0;
  setPageHidden(false);
  dom.window.document.getElementById("root")!.innerHTML = "";
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("Wave 86: zero-shift pre-paint resets and hidden-tab reveal/rAF guards", () => {
  test("Listbox defers active-row scrollIntoView while hidden and reveals once visible", () => {
    setPageHidden(true);
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let scrollIntoViewCalls = 0;
    const origScrollIntoView = dom.window.HTMLElement.prototype.scrollIntoView;
    dom.window.HTMLElement.prototype.scrollIntoView = function () {
      scrollIntoViewCalls += 1;
    };

    const items = ["Alpha", "Beta", "Gamma"];
    try {
      act(() => {
        activeRoot!.render(
          <Listbox<string>
            label="Actions"
            items={items}
            activeIndex={1}
            getKey={(item) => item}
            textValue={(item) => item}
            onOpen={() => {}}
            renderItem={(item) => <span>{item}</span>}
          />,
        );
      });

      // Hidden mount must NOT scroll.
      expect(scrollIntoViewCalls).toBe(0);

      // Highlight change while hidden must NOT scroll.
      act(() => {
        activeRoot!.render(
          <Listbox<string>
            label="Actions"
            items={items}
            activeIndex={2}
            getKey={(item) => item}
            textValue={(item) => item}
            onOpen={() => {}}
            renderItem={(item) => <span>{item}</span>}
          />,
        );
      });
      expect(scrollIntoViewCalls).toBe(0);

      // Becoming visible catches up once.
      act(() => {
        setPageHidden(false);
      });
      expect(scrollIntoViewCalls).toBe(1);

      // When visible, moving highlight scrolls synchronously in useLayoutEffect (pre-paint, no act() needed).
      flushSync(() => {
        activeRoot!.render(
          <Listbox<string>
            label="Actions"
            items={items}
            activeIndex={0}
            getKey={(item) => item}
            textValue={(item) => item}
            onOpen={() => {}}
            renderItem={(item) => <span>{item}</span>}
          />,
        );
      });
      expect(scrollIntoViewCalls).toBe(2);
    } finally {
      dom.window.HTMLElement.prototype.scrollIntoView = origScrollIntoView;
    }
  });

  test("GitHubPage defers double-rAF store.shown() while hidden and cancels mid-flight rAF on hide", () => {
    setPageHidden(true);
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let shownCalls = 0;
    const snapshot = {
      target: { owner: "manaflow-ai", repo: "cmux", number: 1 },
      pr: undefined,
      prError: null,
      checks: null,
      checksError: null,
      merge: { kind: "idle" },
      rerun: { kind: "idle" },
      review: { kind: "idle" },
      comment: { kind: "idle" },
      draft: { kind: "idle" },
      close: { kind: "idle" },
      sync: { kind: "idle" },
      ready: { kind: "idle" },
      edit: { kind: "idle" },
    };
    const store = {
      subscribe: () => () => {},
      getSnapshot: () => snapshot,
      shown: () => {
        shownCalls += 1;
      },
      openOnGitHub: () => {},
      refresh: () => {},
    } as never;
    const strings = {
      language: "en",
      t: (key: string) => key,
      format: (key: string) => key,
    } as never;

    act(() => {
      activeRoot!.render(<GitHubPage store={store} strings={strings} />);
    });

    // While hidden, zero rAF frames should be scheduled and store.shown() must not run.
    expect(rafScheduleCount).toBe(0);
    expect(shownCalls).toBe(0);

    // Become visible -> first rAF schedules.
    act(() => {
      setPageHidden(false);
    });
    expect(rafScheduleCount).toBe(1);
    expect(shownCalls).toBe(0);

    // Hide before first frame completes -> cancels pending rAF!
    act(() => {
      setPageHidden(true);
    });
    expect(rafQueue.size).toBe(0);
    runNextRafFrame();
    expect(shownCalls).toBe(0);

    // Become visible again -> completes two visible frames -> calls store.shown() once.
    act(() => {
      setPageHidden(false);
    });
    expect(rafQueue.size).toBe(1);
    runNextRafFrame();
    expect(shownCalls).toBe(0);
    expect(rafQueue.size).toBe(1);
    runNextRafFrame();
    expect(shownCalls).toBe(1);
  });

  test("CustomizeBar resets naming state synchronously during render when hidden and reshown", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    const previewState = {
      kind: "preview" as const,
      wish: "Compact spacing",
      parts: ["settings" as const],
      problems: [],
    } as never;
    const idleState = { kind: "idle" as const };
    const noneOutcome = { kind: "none" as const };

    act(() => {
      activeRoot!.render(<CustomizeBar state={previewState} outcome={noneOutcome} look="strip" run={() => {}} />);
    });

    // Click Save to open naming input.
    const buttons = Array.from(mount.querySelectorAll<HTMLButtonElement>("button"));
    const saveBtn = buttons.find((b) => b.textContent?.toLowerCase().includes("save"));
    expect(saveBtn).toBeTruthy();
    act(() => {
      saveBtn!.click();
    });
    expect(mount.querySelector("input")).toBeTruthy();

    // Hide bar and reshow synchronously via flushSync (no passive useEffect flush).
    flushSync(() => {
      activeRoot!.render(<CustomizeBar state={idleState} outcome={noneOutcome} look="strip" run={() => {}} />);
    });
    flushSync(() => {
      activeRoot!.render(<CustomizeBar state={previewState} outcome={noneOutcome} look="strip" run={() => {}} />);
    });

    // Naming input must already be cleared on the very first paint after reshowing!
    expect(mount.querySelector("input")).toBeNull();
  });

  test("ArtifactPanel resets copied state synchronously before paint when switching artifact.code", async () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    const artA = {
      kind: "markdown" as const,
      lang: "md",
      title: "Doc A",
      code: "# Alpha",
      render: false,
    } as never;
    const artB = {
      kind: "markdown" as const,
      lang: "md",
      title: "Doc B",
      code: "# Beta",
      render: false,
    } as never;

    act(() => {
      activeRoot!.render(<ArtifactPanel artifact={artA} onClose={() => {}} />);
    });

    const copyBtn = Array.from(mount.querySelectorAll<HTMLButtonElement>("button")).find(
      (b) =>
        b.getAttribute("aria-label")?.toLowerCase().includes("copy") || b.textContent?.toLowerCase().includes("copy"),
    );
    expect(copyBtn).toBeTruthy();
    await act(async () => {
      copyBtn!.click();
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(copyBtn!.getAttribute("aria-label")?.toLowerCase()).toContain("copied");

    // Switch artifact synchronously via flushSync (no passive useEffect) -> copied must already be reset!
    flushSync(() => {
      activeRoot!.render(<ArtifactPanel artifact={artB} onClose={() => {}} />);
    });
    const nextCopyBtn = Array.from(mount.querySelectorAll<HTMLButtonElement>("button")).find(
      (b) =>
        b.getAttribute("aria-label")?.toLowerCase().includes("copy") ||
        b.getAttribute("aria-label")?.toLowerCase().includes("copied"),
    );
    expect(nextCopyBtn!.getAttribute("aria-label")?.toLowerCase()).not.toContain("copied");
  });

  test("QueuedMessageCard resets answering/note state synchronously before paint when promptId changes", async () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let resolveAnswer: ((v: "stale") => void) | undefined;
    const answerHeld = () =>
      new Promise<"stale">((resolve) => {
        resolveAnswer = resolve;
      });

    const makeRow = (promptId: string) =>
      ({
        id: `row-${promptId}`,
        version: 1,
        at: 1000,
        kind: "queued_message",
        incoming: {
          kind: "message",
          message: {
            id: `msg-${promptId}`,
            name: "Alex",
            text: `Hello from ${promptId}`,
            raw: `Hello from ${promptId}`,
            sentAt: 1000,
          },
        },
        queuedMessage: {
          promptId,
          held: true,
          revision: 1,
          updating: false,
        },
      }) as never;

    act(() => {
      activeRoot!.render(
        <TurnActionsContext.Provider value={{ queuedMessages: () => ({ answerHeld }) } as never}>
          <QueuedMessageCard row={makeRow("p1")} onOpen={() => {}} />
        </TurnActionsContext.Provider>,
      );
    });

    const approveBtn = Array.from(mount.querySelectorAll<HTMLButtonElement>("button")).find((b) =>
      b.textContent?.toLowerCase().includes("approve"),
    );
    expect(approveBtn).toBeTruthy();
    act(() => {
      approveBtn!.click();
    });
    expect(approveBtn!.disabled).toBe(true);

    // Switch to prompt p2 synchronously via flushSync -> Approve button must immediately be enabled!
    flushSync(() => {
      activeRoot!.render(
        <TurnActionsContext.Provider value={{ queuedMessages: () => ({ answerHeld }) } as never}>
          <QueuedMessageCard row={makeRow("p2")} onOpen={() => {}} />
        </TurnActionsContext.Provider>,
      );
    });
    const nextApprove = Array.from(mount.querySelectorAll<HTMLButtonElement>("button")).find((b) =>
      b.textContent?.toLowerCase().includes("approve"),
    );
    expect(nextApprove!.disabled).toBe(false);
    resolveAnswer?.("stale");
  });

  test("PullRequestCardBody resets branch copied state synchronously before paint when headRef changes", async () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    const urlA = "https://github.com/manaflow-ai/cmux/pull/42";
    const urlB = "https://github.com/manaflow-ai/cmux/pull/43";
    const makePr = (number: number, url: string, headRef: string) => ({
      pullRequest: {
        url,
        number,
        title: `PR ${number}`,
        state: "open",
        author: "alice",
        updatedAt: "2026-12-29T00:00:00Z",
        baseRef: "main",
        headRef,
        labels: [],
      },
      fetchedAt: Date.now() / 1000 - 5,
    });

    resetPullRequestStore();
    setChipHost(async (method, params) => {
      if (method !== "pr.inspect") return undefined;
      const reqUrl = (params as { url?: string } | undefined)?.url;
      return reqUrl === urlB ? makePr(43, urlB, "feat/b") : makePr(42, urlA, "feat/a");
    });

    try {
      // Pre-populate both PRs so switching urlA -> urlB swaps headRef synchronously in one render.
      await act(async () => {
        activeRoot!.render(<PullRequestCardBody url={urlB} known={{ repo: "manaflow-ai/cmux", number: 43 }} open />);
        for (let i = 0; i < 6; i += 1) await Promise.resolve();
      });
      await act(async () => {
        activeRoot!.render(<PullRequestCardBody url={urlA} known={{ repo: "manaflow-ai/cmux", number: 42 }} open />);
        for (let i = 0; i < 6; i += 1) await Promise.resolve();
      });

      const branchBtn = mount.querySelector<HTMLButtonElement>(".acpmux-pr-card__branches")!;
      expect(branchBtn).toBeTruthy();
      await act(async () => {
        branchBtn.click();
        for (let i = 0; i < 6; i += 1) await Promise.resolve();
      });
      expect(branchBtn.hasAttribute("data-copied")).toBe(true);

      // Switch to cached urlB (feat/b) synchronously via flushSync -> data-copied must clear pre-paint!
      flushSync(() => {
        activeRoot!.render(<PullRequestCardBody url={urlB} known={{ repo: "manaflow-ai/cmux", number: 43 }} open />);
      });
      expect(mount.querySelector<HTMLButtonElement>(".acpmux-pr-card__branches")!.hasAttribute("data-copied")).toBe(
        false,
      );
    } finally {
      setChipHost(undefined);
      resetPullRequestStore();
    }
  });

  test("BackgroundTaskOutputView resets copied state and stickBottom pre-paint when switching task.id", async () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    const makeTask = (id: string) =>
      ({
        id,
        toolCallId: `tc-${id}`,
        processId: `p-${id}`,
        title: `Task ${id}`,
        command: `echo ${id}`,
        state: "running",
        startedAt: 1000,
      }) as never;

    let scrollHeightVal = 400;
    const origScrollH = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "scrollHeight");
    const origClientH = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("acpmux-bg-output__scroll") ? scrollHeightVal : 0;
      },
    });
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("acpmux-bg-output__scroll") ? 100 : 0;
      },
    });

    try {
      act(() => {
        activeRoot!.render(<BackgroundTaskOutputView task={makeTask("t1")} readsOutput={false} />);
      });

      const scroller = mount.querySelector<HTMLElement>(".acpmux-bg-output__scroll")!;
      expect(scroller).toBeTruthy();

      // Simulate user scrolling up on Task 1 (disengages stickBottom) and clicking Copy command.
      scroller.scrollTop = 10;
      act(() => {
        scroller.dispatchEvent(new dom.window.Event("scroll"));
      });
      const copyCmdBtn = mount.querySelector<HTMLButtonElement>(".acpmux-bg-output__copy")!;
      expect(copyCmdBtn).toBeTruthy();
      await act(async () => {
        copyCmdBtn.click();
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(copyCmdBtn.getAttribute("data-copied")).toBe("true");

      // Switch to Task 2 synchronously via flushSync -> copiedCmd resets AND stickBottom restores before scroll useLayoutEffect!
      scrollHeightVal = 520;
      flushSync(() => {
        activeRoot!.render(<BackgroundTaskOutputView task={makeTask("t2")} readsOutput={false} />);
      });
      expect(mount.querySelector<HTMLButtonElement>(".acpmux-bg-output__copy")!.hasAttribute("data-copied")).toBe(
        false,
      );
      expect(scroller.scrollTop).toBe(520);
    } finally {
      if (origScrollH) Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", origScrollH);
      if (origClientH) Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", origClientH);
    }
  });
});
