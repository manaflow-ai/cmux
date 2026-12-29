// l10n-allow-file: regression test fixtures, not shipped UI.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

type ROEntry = { target: Element; contentRect: DOMRectReadOnly };
type ResizeHarness = {
  trigger: (targets: Element[], rectOverride?: DOMRect) => void;
};

function makeRect(x: number, y: number, w: number, h: number): DOMRect {
  return {
    x,
    y,
    left: x,
    top: y,
    right: x + w,
    bottom: y + h,
    width: w,
    height: h,
    toJSON() {
      return {};
    },
  } as DOMRect;
}

function installJsdomDom(html = `<div id="root"></div>`) {
  const dom = new JSDOM(`<!doctype html><html><body>${html}</body></html>`, {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole: new VirtualConsole(),
  });
  const w = dom.window as unknown as Record<string, unknown>;
  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "navigator",
    "Node",
    "Element",
    "HTMLElement",
    "HTMLButtonElement",
    "HTMLDivElement",
    "DOMRect",
    "ResizeObserver",
    "IntersectionObserver",
    "MutationObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "matchMedia",
    "localStorage",
    "IS_REACT_ACT_ENVIRONMENT",
  ];
  const saved = keys.map((k) => [k, k in scope, scope[k]] as const);
  for (const k of keys) {
    if (k in w) scope[k] = w[k];
  }
  scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  scope.requestAnimationFrame = (cb: FrameRequestCallback) => {
    cb(0);
    return 1;
  };
  scope.cancelAnimationFrame = () => {};
  scope.matchMedia = () => ({
    matches: false,
    media: "",
    onchange: null,
    addListener() {},
    removeListener() {},
    addEventListener() {},
    removeEventListener() {},
    dispatchEvent() {
      return false;
    },
  });
  scope.IntersectionObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  scope.IS_REACT_ACT_ENVIRONMENT = true;
  w.requestAnimationFrame = scope.requestAnimationFrame;
  w.cancelAnimationFrame = scope.cancelAnimationFrame;
  w.IntersectionObserver = scope.IntersectionObserver;
  w.matchMedia = scope.matchMedia;
  return {
    dom,
    setHidden(hidden: boolean) {
      Object.defineProperty(dom.window.document, "hidden", { configurable: true, get: () => hidden });
      Object.defineProperty(dom.window.document, "visibilityState", {
        configurable: true,
        get: () => (hidden ? "hidden" : "visible"),
      });
      dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
    },
    restore: () => teardownDom(saved, { scope }),
  };
}

function installResizeHarness(): ResizeHarness {
  const instances = new Set<{ cb: ResizeObserverCallback; targets: Set<Element> }>();
  class FakeRO {
    private rec: { cb: ResizeObserverCallback; targets: Set<Element> };
    constructor(cb: ResizeObserverCallback) {
      this.rec = { cb, targets: new Set() };
      instances.add(this.rec);
    }
    observe(target: Element) {
      this.rec.targets.add(target);
    }
    unobserve(target: Element) {
      this.rec.targets.delete(target);
    }
    disconnect() {
      this.rec.targets.clear();
      instances.delete(this.rec);
    }
  }
  (globalThis as Record<string, unknown>).ResizeObserver = FakeRO;
  (window as unknown as Record<string, unknown>).ResizeObserver = FakeRO;
  return {
    trigger(targets: Element[], rectOverride?: DOMRect) {
      for (const inst of Array.from(instances)) {
        const entries: ROEntry[] = [];
        for (const t of targets) {
          if (inst.targets.has(t)) {
            entries.push({ target: t, contentRect: rectOverride ?? t.getBoundingClientRect() });
          }
        }
        if (entries.length > 0) {
          inst.cb(entries as unknown as ResizeObserverEntry[], {} as ResizeObserver);
        }
      }
    },
  };
}

describe("Wave 24 zero-shift WorkflowTasks, HeadSummary, SubagentDoneLine, and SubagentTray", () => {
  let cleanup: (() => Promise<void> | void) | undefined;

  afterEach(async () => {
    const fn = cleanup;
    cleanup = undefined;
    await fn?.();
  });

  test("WorkflowTasks OutputPreview preserves overflow state while hidden and flushes synchronously on visibility return", async () => {
    const env = installJsdomDom();
    const harness = installResizeHarness();
    const { WorkflowAgentRow } = await import("../src/agent-session/acpmux/session-info/WorkflowTasks");

    let mdClientH = 40;
    let mdScrollH = 120;
    const origCH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    const origSH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollHeight");
    Object.defineProperty(HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return this.classList?.contains("acpmux-workflow-agent__markdown") ? mdClientH : 200;
      },
    });
    Object.defineProperty(HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        return this.classList?.contains("acpmux-workflow-agent__markdown") ? mdScrollH : 200;
      },
    });

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origCH) Object.defineProperty(HTMLElement.prototype, "clientHeight", origCH);
      if (origSH) Object.defineProperty(HTMLElement.prototype, "scrollHeight", origSH);
      await env.restore();
    };

    const workflow = {
      id: "wf-1",
      runId: "run-1",
      name: "Review",
      state: "completed" as const,
      startedAt: 1000,
      endedAt: 5000,
      phases: [],
      agents: [],
    };
    const agent = {
      id: "ag-1",
      name: "Reviewer",
      state: "completed" as const,
      startedAt: 1000,
      endedAt: 4000,
      result: "Long output line 1\n\nLong output line 2\n\nLong output line 3",
    };

    act(() => {
      root = createRoot(mount);
      root.render(
        <ul>
          <WorkflowAgentRow workflow={workflow as never} agent={agent as never} now={5000} />
        </ul>,
      );
    });

    const toggle = mount.querySelector<HTMLButtonElement>("button")!;
    expect(toggle).not.toBeNull();
    act(() => {
      toggle.click();
    });

    const md = mount.querySelector<HTMLElement>(".acpmux-workflow-agent__markdown")!;
    expect(md).not.toBeNull();
    expect(md.getAttribute("data-more")).toBe("true");

    // Hide page and widen/collapse height while hidden: must preserve data-more while hidden.
    env.setHidden(true);
    mdClientH = 120;
    mdScrollH = 120;
    act(() => {
      harness.trigger([md]);
    });
    expect(md.getAttribute("data-more")).toBe("true");

    // Returning visibility flushes the deferred overflow measurement synchronously.
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      env.setHidden(false);
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(md.getAttribute("data-more")).toBeNull();
  });

  test("HeadSummary preserves summary level while hidden and flushes synchronously on visibility return", async () => {
    const env = installJsdomDom();
    const harness = installResizeHarness();
    const { HeadSummary } = await import("../src/agent-session/acpmux/subagents/HeadSummary");
    const { translate } = await import("../src/agent-session/acpmux/i18n");

    let boxWidth = 600;
    const origCW = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    Object.defineProperty(HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        return this.classList?.contains("acpmux-running-tray__summary-line") ? boxWidth : 100;
      },
    });
    HTMLElement.prototype.getBoundingClientRect = function () {
      const form = this.getAttribute?.("data-form");
      if (form === "long") return makeRect(0, 0, 180, 16);
      if (form === "short") return makeRect(0, 0, 90, 16);
      if (form === "count") return makeRect(0, 0, 32, 16);
      if (form === "named") return makeRect(0, 0, 140, 16);
      if (this.hasAttribute?.("data-probe")) return makeRect(0, 0, 12, 16);
      if (this.classList?.contains("acpmux-running-tray__summary-line")) return makeRect(0, 0, boxWidth, 20);
      return origRect.call(this);
    };

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origCW) Object.defineProperty(HTMLElement.prototype, "clientWidth", origCW);
      HTMLElement.prototype.getBoundingClientRect = origRect;
      await env.restore();
    };

    const parts = [
      {
        key: "subagent:claude",
        kind: "subagent" as const,
        harness: "claude",
        items: [
          { id: "a1", kind: "subagent" as const, name: "Explore codebase", state: "running" as const, startedAt: 1000 },
          { id: "a2", kind: "subagent" as const, name: "Run tests", state: "running" as const, startedAt: 1000 },
        ],
      },
      {
        key: "command",
        kind: "command" as const,
        items: [{ id: "c1", kind: "command" as const, name: "bun test", state: "running" as const, startedAt: 1000 }],
      },
    ];

    act(() => {
      root = createRoot(mount);
      root.render(
        <HeadSummary
          t={translate}
          parts={parts as never}
          separator=" · "
          markSize={14}
          mark={() => <span />}
          nameOf={(item) => item.id}
        />,
      );
    });

    const summary = mount.querySelector<HTMLElement>(".acpmux-summary-text")!;
    const summaryLine = mount.querySelector<HTMLElement>(".acpmux-running-tray__summary-line")!;
    expect(summary).not.toBeNull();
    expect(summaryLine).not.toBeNull();
    const wideForm = summary.getAttribute("data-summary");
    expect(wideForm).toBe("long");

    // Hide page and narrow box while hidden: must keep wide form while hidden.
    env.setHidden(true);
    boxWidth = 90;
    act(() => {
      harness.trigger([summaryLine], makeRect(0, 0, 90, 20));
    });
    expect(summary.getAttribute("data-summary")).toBe("long");

    // Returning visibility flushes the narrower summary form synchronously before paint.
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      env.setHidden(false);
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(summary.getAttribute("data-summary")).not.toBe("long");
  });

  test("SubagentDoneLine ReportPreview preserves overflow state while hidden and flushes synchronously on visibility return", async () => {
    const env = installJsdomDom();
    const harness = installResizeHarness();
    const { SubagentDoneLine } = await import("../src/agent-session/acpmux/subagents/SubagentDoneLine");
    const { DoneReportLookContext } = await import("../src/agent-session/acpmux/subagents/subagentDoneLineModel");
    const { SUBAGENT_DONE } = await import("../src/agent-session/acpmux/subagents/subagentRows");

    let mdClientH = 36;
    let mdScrollH = 120;
    const origCH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    const origSH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollHeight");
    Object.defineProperty(HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return this.classList?.contains("cv-subagent-done__markdown") ? mdClientH : 200;
      },
    });
    Object.defineProperty(HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        return this.classList?.contains("cv-subagent-done__markdown") ? mdScrollH : 200;
      },
    });

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origCH) Object.defineProperty(HTMLElement.prototype, "clientHeight", origCH);
      if (origSH) Object.defineProperty(HTMLElement.prototype, "scrollHeight", origSH);
      await env.restore();
    };

    const row = {
      id: `${SUBAGENT_DONE}:chat/toolu_1`,
      kind: SUBAGENT_DONE,
      version: 1,
      at: 5000,
      subagents: [
        {
          id: "chat/toolu_1",
          parent: null,
          name: "Reviewer",
          task: "Audit layout shifts",
          state: "completed" as const,
          startedAt: 1000,
          endedAt: 5000,
          lastMessage: "Completed the audit with several findings across panels.\n\nDetails follow below.",
        },
      ],
    };

    act(() => {
      root = createRoot(mount);
      root.render(
        <DoneReportLookContext.Provider value="preview">
          <SubagentDoneLine row={row as never} />
        </DoneReportLookContext.Provider>,
      );
    });

    const md = mount.querySelector<HTMLElement>(".cv-subagent-done__markdown")!;
    expect(md).not.toBeNull();
    expect(md.getAttribute("data-more")).toBe("true");

    // Hide page and resize to fit while hidden: must preserve data-more while hidden.
    env.setHidden(true);
    mdClientH = 120;
    mdScrollH = 120;
    act(() => {
      harness.trigger([md]);
    });
    expect(md.getAttribute("data-more")).toBe("true");

    // Returning visibility flushes the deferred measurement synchronously.
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      env.setHidden(false);
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(md.getAttribute("data-more")).toBeNull();
  });

  test("SubagentTray preserves wide/narrow breakpoint while hidden and flushes synchronously on visibility return", async () => {
    const env = installJsdomDom();
    const harness = installResizeHarness();
    const { SubagentTray } = await import("../src/agent-session/acpmux/subagents/SubagentTray");

    let trayWidth = 640;
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList?.contains("acpmux-running-tray")) return makeRect(0, 0, trayWidth, 40);
      return origRect.call(this);
    };

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      HTMLElement.prototype.getBoundingClientRect = origRect;
      await env.restore();
    };

    const items = [
      {
        id: "sub-1",
        kind: "agent" as const,
        agent: {
          id: "sub-1",
          parent: null,
          name: "Codebase audit",
          task: "Audit",
          state: "running" as const,
          startedAt: 1000,
        },
      },
    ];

    act(() => {
      root = createRoot(mount);
      root.render(
        <SubagentTray
          chat="chat-wave24"
          foldHeadLook="line"
          items={items as never}
          working
          waiting={new Set()}
          onOpen={() => {}}
        />,
      );
    });

    const tray = mount.querySelector<HTMLElement>(".acpmux-running-tray")!;
    expect(tray).not.toBeNull();
    expect(tray.hasAttribute("data-narrow")).toBe(false);

    // Hide page and shrink tray below 400px while hidden: must NOT flip data-narrow while hidden.
    env.setHidden(true);
    trayWidth = 280;
    act(() => {
      harness.trigger([tray], makeRect(0, 0, 280, 40));
    });
    expect(tray.hasAttribute("data-narrow")).toBe(false);

    // Returning visibility flushes the narrow breakpoint synchronously before paint.
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      env.setHidden(false);
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(tray.hasAttribute("data-narrow")).toBe(true);
  });
});
