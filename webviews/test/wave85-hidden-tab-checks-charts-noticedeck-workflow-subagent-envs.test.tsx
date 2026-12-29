import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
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
Object.defineProperty(scope, "getComputedStyle", {
  configurable: true,
  writable: true,
  value: dom.window.getComputedStyle.bind(dom.window),
});
Object.defineProperty(scope, "requestAnimationFrame", {
  configurable: true,
  writable: true,
  value: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0),
});
Object.defineProperty(scope, "cancelAnimationFrame", {
  configurable: true,
  writable: true,
  value: (id: number) => clearTimeout(id),
});
Object.defineProperty(scope, "navigator", { configurable: true, writable: true, value: dom.window.navigator });
(globalThis as unknown as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;

type ResizeCb = (entries: ResizeObserverEntry[]) => void;
const resizeCallbacks = new Set<{ cb: ResizeCb; targets: Set<Element> }>();

class ControllableResizeObserver {
  private readonly entry: { cb: ResizeCb; targets: Set<Element> };
  constructor(cb: ResizeCb) {
    this.entry = { cb, targets: new Set() };
    resizeCallbacks.add(this.entry);
  }
  observe(target: Element) {
    this.entry.targets.add(target);
  }
  unobserve(target: Element) {
    this.entry.targets.delete(target);
  }
  disconnect() {
    this.entry.targets.clear();
    resizeCallbacks.delete(this.entry);
  }
}

scope.ResizeObserver = ControllableResizeObserver;
(dom.window as unknown as Record<string, unknown>).ResizeObserver = ControllableResizeObserver;

function fireResize(entries: Array<{ target: Element; contentRect: { width: number; height: number } }>) {
  for (const reg of resizeCallbacks) {
    const matched = entries.filter((item) => reg.targets.has(item.target));
    if (matched.length > 0) {
      reg.cb(matched as unknown as ResizeObserverEntry[]);
    }
  }
}

function setPageHidden(hidden: boolean) {
  if (hidden) {
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  } else {
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  }
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

const { ChecksDashboard } = await import("../src/pages/github/ChecksDashboard");
const { LineChart } = await import("../src/pages/chief-usage/charts");
const { NoticeDeck } = await import("../src/ui/NoticeDeck");
const { WorkflowTasks } = await import("../src/agent-session/acpmux/session-info/WorkflowTasks");
const { SubagentDoneLine } = await import("../src/agent-session/acpmux/subagents/SubagentDoneLine");
const { DoneReportLookContext } = await import("../src/agent-session/acpmux/subagents/subagentDoneLineModel");
const { SUBAGENT_DONE } = await import("../src/agent-session/acpmux/subagents/subagentRows");
const { EnvironmentsSetup } = await import("../src/pages/settings/components/EnvironmentsSetup");
const { renderCard, settle } = await import("../src/pages/settings/testing");

let activeRoot: Root | null = null;

afterEach(() => {
  if (activeRoot) {
    act(() => {
      activeRoot!.unmount();
    });
    activeRoot = null;
  }
  setPageHidden(false);
  dom.window.document.getElementById("root")!.innerHTML = "";
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("Wave 85: hidden-tab layout measurement and scrollIntoView guards", () => {
  test("ChecksDashboard skips grid column measurement while hidden and catches up on visibility return", () => {
    setPageHidden(true);
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let gridColumns = "1fr 1fr";
    let probeReads = 0;
    const origGCS = dom.window.getComputedStyle.bind(dom.window);
    const patchedGCS = ((el: Element, pseudo?: string | null) => {
      const style = origGCS(el, pseudo);
      if (el.classList.contains("gh-ci-probe")) {
        return new Proxy(style, {
          get(target, prop) {
            if (prop === "gridTemplateColumns") {
              probeReads += 1;
              return gridColumns;
            }
            const v = Reflect.get(target, prop);
            return typeof v === "function" ? v.bind(target) : v;
          },
        });
      }
      return style;
    }) as typeof dom.window.getComputedStyle;
    dom.window.getComputedStyle = patchedGCS;
    scope.getComputedStyle = patchedGCS;

    const strings = {
      language: "en",
      t: (key: string) => key,
      format: (key: string) => key,
    } as never;

    try {
      act(() => {
        activeRoot!.render(
          <ChecksDashboard
            checks={{
              head: "abc",
              settled: true,
              jobs: [
                {
                  id: 1,
                  name: "build",
                  workflow: "CI",
                  state: "failed",
                  startedAt: "2026-01-01T00:00:00Z",
                  completedAt: "2026-01-01T00:01:00Z",
                  url: "https://x/1",
                },
                {
                  id: 2,
                  name: "test",
                  workflow: "CI",
                  state: "failed",
                  startedAt: "2026-01-01T00:00:00Z",
                  completedAt: "2026-01-01T00:01:00Z",
                  url: "https://x/2",
                },
              ],
            }}
            rerun={{ kind: "idle" } as never}
            store={{ rerunFailed: () => {} } as never}
            strings={strings}
            now={() => 1_700_000_000_000}
            open={() => {}}
          />,
        );
      });

      const list = mount.querySelector<HTMLElement>(".gh-ci-list")!;
      expect(list).toBeTruthy();
      expect(probeReads).toBe(0);

      // Resize delivery while hidden must not probe computed grid tracks.
      fireResize([{ target: list, contentRect: { width: 900, height: 300 } }]);
      expect(probeReads).toBe(0);

      // Returning to visible catches up immediately.
      act(() => {
        setPageHidden(false);
      });
      expect(probeReads).toBe(1);

      // Further hidden resize while parked does not re-probe.
      gridColumns = "1fr";
      setPageHidden(true);
      fireResize([{ target: list, contentRect: { width: 420, height: 300 } }]);
      expect(probeReads).toBe(1);
    } finally {
      dom.window.getComputedStyle = origGCS;
      scope.getComputedStyle = origGCS;
    }
  });

  test("chief-usage LineChart skips clientWidth reads while hidden and catches up on visibility return", () => {
    setPageHidden(true);
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let boxWidth = 520;
    let widthReads = 0;
    const origCreate = dom.window.document.createElement.bind(dom.window.document);
    dom.window.document.createElement = ((tag: string, opts?: ElementCreationOptions) => {
      const el = origCreate(tag, opts);
      if (tag === "div") {
        Object.defineProperty(el, "clientWidth", {
          configurable: true,
          get: () => {
            if (el.classList.contains("cu-chart")) widthReads += 1;
            return boxWidth;
          },
        });
      }
      return el;
    }) as typeof dom.window.document.createElement;

    const strings = {
      language: "en",
      t: (key: string) => key,
      format: (key: string) => key,
    } as never;

    try {
      act(() => {
        activeRoot!.render(
          <LineChart
            series={[
              {
                t: 1_700_000_000_000,
                input: 10,
                cache_read: 5,
                cache_write: 0,
                output: 5,
                usd: 0.1,
                hit: 0.5,
                units: 1,
                turns: 1,
                ms_p50: 100,
                ms_p95: 200,
              },
              {
                t: 1_700_003_600_000,
                input: 20,
                cache_read: 10,
                cache_write: 0,
                output: 10,
                usd: 0.2,
                hit: 0.6,
                units: 2,
                turns: 2,
                ms_p50: 120,
                ms_p95: 250,
              },
            ]}
            bucket="hour"
            strings={strings}
            measure="usd"
          />,
        );
      });

      const chart = mount.querySelector<HTMLElement>(".cu-chart")!;
      const svg = chart.querySelector("svg")!;
      expect(widthReads).toBe(0);
      expect(svg.getAttribute("width")).toBe("640");

      boxWidth = 780;
      fireResize([{ target: chart, contentRect: { width: 780, height: 120 } }]);
      expect(widthReads).toBe(0);
      expect(svg.getAttribute("width")).toBe("640");

      act(() => {
        setPageHidden(false);
      });
      expect(widthReads).toBeGreaterThan(0);
      expect(svg.getAttribute("width")).toBe("780");
    } finally {
      dom.window.document.createElement = origCreate;
    }
  });

  test("NoticeDeck defers natural height and width reads while hidden and catches up once visible", () => {
    setPageHidden(true);
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let deckWidth = 360;
    let cardHeight = 56;
    let heightReads = 0;

    const origOffsetH = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "offsetHeight");
    const origClientW = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientWidth");
    Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("notice-inner")) {
          heightReads += 1;
          return cardHeight;
        }
        return 0;
      },
    });
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("ui-notice-deck")) return deckWidth;
        return 0;
      },
    });

    try {
      act(() => {
        activeRoot!.render(
          <NoticeDeck
            entries={[
              {
                spec: { id: "n1", title: "Background notice", tone: "info" },
                shownAt: 1,
                dismiss: () => {},
              } as never,
            ]}
            draw={(entry) => <div className="notice-inner">{entry.spec.title}</div>}
          />,
        );
      });

      const deck = mount.querySelector<HTMLElement>(".ui-notice-deck")!;
      expect(deck).toBeTruthy();
      expect(heightReads).toBe(0);

      // Resize while hidden must not read card heights.
      deckWidth = 280;
      fireResize([{ target: deck, contentRect: { width: 280, height: 60 } }]);
      expect(heightReads).toBe(0);

      // Becoming visible measures card heights and updates deck width.
      cardHeight = 68;
      act(() => {
        setPageHidden(false);
      });
      expect(heightReads).toBeGreaterThan(0);

      // Subsequent hide/show without card or width changes does not redundantly re-read heights.
      const readsAfterVisible = heightReads;
      act(() => {
        setPageHidden(true);
      });
      act(() => {
        setPageHidden(false);
      });
      expect(heightReads).toBe(readsAfterVisible);
    } finally {
      if (origOffsetH) Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", origOffsetH);
      if (origClientW) Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", origClientW);
    }
  });

  test("WorkflowTasks OutputPreview skips overflow reads while hidden and catches up on visibility return", async () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let scrollH = 140;
    let clientH = 40;
    let scrollReads = 0;
    const origScrollH = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "scrollHeight");
    const origClientH = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("acpmux-workflow-agent__markdown")) {
          scrollReads += 1;
          return scrollH;
        }
        return 0;
      },
    });
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("acpmux-workflow-agent__markdown")) return clientH;
        return 0;
      },
    });

    try {
      setPageHidden(true);
      await act(async () => {
        activeRoot!.render(
          <WorkflowTasks
            workflows={
              [
                {
                  id: "wf-1",
                  name: "Build",
                  state: "completed",
                  startedAt: 1,
                  endedAt: 2,
                  phases: [],
                  agents: [
                    {
                      id: "ag-1",
                      name: "Worker",
                      state: "completed",
                      result: "line 1\nline 2\nline 3",
                      startedAt: 1,
                      endedAt: 2,
                    },
                  ],
                },
              ] as never
            }
            onStop={async () => {}}
            onStopCommand={async () => {}}
          />,
        );
      });

      for (let pass = 0; pass < 3; pass += 1) {
        const btn = mount.querySelector<HTMLButtonElement>('button[aria-expanded="false"]');
        if (!btn) break;
        await act(async () => {
          btn.click();
        });
      }

      const preview = mount.querySelector<HTMLElement>(".acpmux-workflow-agent__markdown")!;
      expect(preview).toBeTruthy();
      expect(scrollReads).toBe(0);
      expect(preview.hasAttribute("data-more")).toBe(false);

      fireResize([{ target: preview, contentRect: { width: 320, height: 40 } }]);
      expect(scrollReads).toBe(0);

      act(() => {
        setPageHidden(false);
      });
      expect(scrollReads).toBeGreaterThan(0);
      expect(preview.hasAttribute("data-more")).toBe(true);
    } finally {
      if (origScrollH) Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", origScrollH);
      if (origClientH) Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", origClientH);
    }
  });

  test("SubagentDoneLine ReportPreview skips overflow reads while hidden and catches up on visibility return", () => {
    setPageHidden(true);
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let scrollH = 120;
    let clientH = 40;
    let scrollReads = 0;
    const origScrollH = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "scrollHeight");
    const origClientH = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("cv-subagent-done__markdown")) {
          scrollReads += 1;
          return scrollH;
        }
        return 0;
      },
    });
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("cv-subagent-done__markdown")) return clientH;
        return 0;
      },
    });

    try {
      act(() => {
        activeRoot!.render(
          <DoneReportLookContext.Provider value="preview">
            <SubagentDoneLine
              row={{
                id: "done-0",
                version: 1,
                at: 5_000,
                kind: SUBAGENT_DONE,
                subagents: [
                  {
                    id: "sa-1",
                    parent: null,
                    name: "Worker",
                    task: "Audit",
                    state: "completed",
                    startedAt: 0,
                    endedAt: 5_000,
                    result: "Line one\n\nLine two\n\nLine three",
                  },
                ],
              }}
            />
          </DoneReportLookContext.Provider>,
        );
      });

      const md = mount.querySelector<HTMLElement>(".cv-subagent-done__markdown")!;
      expect(md).toBeTruthy();
      expect(scrollReads).toBe(0);
      expect(md.hasAttribute("data-more")).toBe(false);

      fireResize([{ target: md, contentRect: { width: 220, height: 40 } }]);
      expect(scrollReads).toBe(0);

      act(() => {
        setPageHidden(false);
      });
      expect(scrollReads).toBeGreaterThan(0);
      expect(md.hasAttribute("data-more")).toBe(true);
    } finally {
      if (origScrollH) Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", origScrollH);
      if (origClientH) Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", origClientH);
    }
  });

  test("EnvironmentsSetup defers deep-link scrollIntoView while hidden and scrolls once visible", async () => {
    setPageHidden(true);
    let scrollCount = 0;
    const origScrollIntoView = dom.window.HTMLElement.prototype.scrollIntoView;
    dom.window.HTMLElement.prototype.scrollIntoView = function (this: HTMLElement) {
      if (this.getAttribute("data-project-setup-part") === "secrets") {
        scrollCount += 1;
      }
    };

    const page = await renderCard(<EnvironmentsSetup title="Projects" focus="secrets" />);
    try {
      await settle();
      await settle();
      const target = page.container.querySelector<HTMLElement>('[data-project-setup-part="secrets"]');
      expect(target).toBeTruthy();
      // Deep-link scroll must NOT fire or get dropped while the tab is hidden.
      expect(scrollCount).toBe(0);

      act(() => {
        setPageHidden(false);
      });
      expect(scrollCount).toBe(1);
    } finally {
      page.unmount();
      dom.window.HTMLElement.prototype.scrollIntoView = origScrollIntoView;
    }
  });
});
