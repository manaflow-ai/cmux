// l10n-allow-file: regression test fixtures, not shipped UI.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act, Profiler, useRef } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

type ROEntry = { target: Element; contentRect: DOMRectReadOnly };
type ResizeHarness = {
  trigger: (targets: Element[]) => void;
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
    "history",
    "location",
    "scrollTo",
    "Node",
    "Element",
    "HTMLElement",
    "HTMLInputElement",
    "HTMLButtonElement",
    "HTMLDivElement",
    "HTMLFieldSetElement",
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
  scope.scrollTo = () => {};
  w.scrollTo = () => {};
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
    trigger(targets: Element[]) {
      for (const inst of Array.from(instances)) {
        const entries: ROEntry[] = [];
        for (const t of targets) {
          if (inst.targets.has(t)) {
            entries.push({ target: t, contentRect: t.getBoundingClientRect() });
          }
        }
        if (entries.length > 0) {
          inst.cb(entries as unknown as ResizeObserverEntry[], {} as ResizeObserver);
        }
      }
    },
  };
}

describe("Wave 23 zero-shift TaskGoalStrip, EnvQuickSection, EnvironmentsSetup, and QuickModelMenu", () => {
  let cleanup: (() => Promise<void> | void) | undefined;

  afterEach(async () => {
    const fn = cleanup;
    cleanup = undefined;
    await fn?.();
  });

  test("TaskGoalStrip preserves cut state while hidden and flushes re-measurement synchronously on visibility return", async () => {
    const env = installJsdomDom();
    const harness = installResizeHarness();
    const { TaskGoalStrip } = await import("../src/agent-session/acpmux/TaskGoalStrip");

    let textClientWidth = 120;
    let textScrollWidth = 300;
    const origCW = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    const origSW = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollWidth");
    Object.defineProperty(HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        return this.classList?.contains("acpmux-goal-objective") ? textClientWidth : 400;
      },
    });
    Object.defineProperty(HTMLElement.prototype, "scrollWidth", {
      configurable: true,
      get() {
        return this.classList?.contains("acpmux-goal-objective") ? textScrollWidth : 400;
      },
    });

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origCW) Object.defineProperty(HTMLElement.prototype, "clientWidth", origCW);
      if (origSW) Object.defineProperty(HTMLElement.prototype, "scrollWidth", origSW);
      await env.restore();
    };

    let commits = 0;
    const goal = {
      objective: "Finish the timeout fix and verify the retry behavior across panes",
      status: "active" as const,
    };
    act(() => {
      root = createRoot(mount);
      root.render(
        <Profiler
          id="goal"
          onRender={() => {
            commits += 1;
          }}
        >
          <TaskGoalStrip goal={goal} command={async () => true} harness="codex" />
        </Profiler>,
      );
    });

    const textEl = mount.querySelector<HTMLElement>(".acpmux-goal-objective")!;
    expect(textEl).not.toBeNull();
    const commitsBeforeHidden = commits;

    // Hide page and collapse/widen dimensions while hidden: must NOT commit while hidden.
    env.setHidden(true);
    textClientWidth = 420;
    textScrollWidth = 300;
    act(() => {
      harness.trigger([textEl]);
    });
    expect(commits).toBe(commitsBeforeHidden);

    // Returning visibility flushes the deferred cut-state update synchronously via flushSync.
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      env.setHidden(false);
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(commits).toBeGreaterThan(commitsBeforeHidden);
  });

  test("EnvQuickSection defers hidden resize slot recalculation and flushes synchronously on visibility return", async () => {
    const env = installJsdomDom();
    const harness = installResizeHarness();
    const { UiProvider } = await import("../src/ui/UiProvider");
    const { EnvQuickSection } = await import("../src/agent-session/acpmux/cloudOptions/EnvQuickSection");

    let listHeight = 120;
    const origCH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    Object.defineProperty(HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return this.classList?.contains("cloud-options-envq-rows") ? listHeight : 200;
      },
    });

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origCH) Object.defineProperty(HTMLElement.prototype, "clientHeight", origCH);
      await env.restore();
    };

    const environment = {
      id: "env_personal",
      scope: "personal" as const,
      name: "Default",
      is_default: true,
      setup_script: null,
      env_vars: [{ name: "PORT", value: "3000" }],
      secrets: [],
      network: { mode: "full" as const, package_managers: true, domains: [] },
      created_at: "2026-12-01T00:00:00Z",
      updated_at: "2026-12-01T00:00:00Z",
      updated_by: null,
    };

    const call = async (method: string) => {
      if (method === "cloud.environment.list") return [environment];
      return {};
    };

    await act(async () => {
      root = createRoot(mount);
      root.render(
        <UiProvider container={mount}>
          <EnvQuickSection value={{}} onChange={() => {}} call={call} onOpenSetup={() => {}} />
        </UiProvider>,
      );
      for (let i = 0; i < 15 && !mount.querySelector(".cloud-options-envq-rows"); i += 1) {
        await new Promise<void>((resolve) => queueMicrotask(resolve));
      }
    });

    const listEl = mount.querySelector<HTMLElement>(".cloud-options-envq-rows")!;
    expect(listEl).not.toBeNull();
    const initialRows = mount.querySelectorAll(".cloud-options-envq-row").length;
    expect(initialRows).toBeGreaterThanOrEqual(2);

    // Hide page and grow height while hidden: must defer recalculation while hidden.
    env.setHidden(true);
    listHeight = 400;
    act(() => {
      harness.trigger([listEl]);
    });
    expect(mount.querySelectorAll(".cloud-options-envq-row").length).toBe(initialRows);

    // Returning visibility flushes the deferred slot expansion synchronously before paint.
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      env.setHidden(false);
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(mount.querySelectorAll(".cloud-options-envq-row").length).toBeGreaterThan(initialRows);
  });

  test("QuickModelMenu guards compact rail minWidth floor against hidden-tab collapse and syncs on visibility return", async () => {
    const env = installJsdomDom();
    const harness = installResizeHarness();
    const { QuickModelMenu } = await import("../src/agent-session/acpmux/QuickModelMenu");
    const { OnNewTab } = await import("../src/agent-session/acpmux/newTabComposer");

    let popupWidth = 310;
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList?.contains("ui-popup")) return makeRect(0, 0, popupWidth, 280);
      return origRect.call(this);
    };

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      HTMLElement.prototype.getBoundingClientRect = origRect;
      await env.restore();
    };

    const makeFamily = (id: string, name: string) => ({
      id,
      name,
      models: [{ id: `${id}-a`, label: `${name} A`, family: id }],
      more: [],
    });

    function Harness() {
      const trigger = useRef<HTMLButtonElement | null>(null);
      return (
        <OnNewTab.Provider value={true}>
          <QuickModelMenu
            open={true}
            onOpenChange={() => {}}
            trigger={trigger}
            chip={{ "data-menu": "model", label: "Model", title: "Model" }}
            menu={
              {
                widthLook: "compact",
                models: [],
                current: "claude-a",
                onModel() {},
                families: {
                  list: [makeFamily("claude", "Claude"), makeFamily("codex", "Codex")],
                  current: "claude",
                  onPick() {},
                },
              } as never
            }
            onMore={() => {}}
          >
            Model
          </QuickModelMenu>
        </OnNewTab.Provider>
      );
    }

    await act(async () => {
      root = createRoot(mount);
      root.render(<Harness />);
      for (let i = 0; i < 15 && !document.body.querySelector(".ui-popup"); i += 1) {
        await new Promise<void>((resolve) => queueMicrotask(resolve));
      }
    });

    const popup = document.body.querySelector<HTMLElement>(".ui-popup")!;
    expect(popup).not.toBeNull();
    act(() => {
      harness.trigger([popup]);
    });
    expect(popup.style.minWidth).toContain("310px");

    // Hide page and fire a resize while hidden: must not update minWidth while hidden.
    env.setHidden(true);
    popupWidth = 380;
    act(() => {
      harness.trigger([popup]);
    });
    expect(popup.style.minWidth).toContain("310px");

    // Visibility return applies the wider minWidth floor immediately.
    env.setHidden(false);
    expect(popup.style.minWidth).toContain("380px");
  });

  test("EnvironmentsSetup scrolls targeted deep-link section into view synchronously in useLayoutEffect before paint", async () => {
    const env = installJsdomDom();
    installResizeHarness();
    const { QueryClientProvider } = await import("@tanstack/react-query");
    const { createMockClient, mockCmuxAccount } = await import("../src/pages/settings/mockProvider");
    const { SettingsStore } = await import("../src/pages/settings/store");
    const { SettingsContext } = await import("../src/pages/settings/context");
    const { UiProvider } = await import("../src/ui/UiProvider");
    const { EnvironmentsSetup } = await import("../src/pages/settings/components/EnvironmentsSetup");

    const scrolledCalls: Array<{ part: string; behavior?: ScrollBehavior; block?: ScrollLogicalPosition }> = [];
    const origScrollIntoView = HTMLElement.prototype.scrollIntoView;
    HTMLElement.prototype.scrollIntoView = function (arg?: boolean | ScrollIntoViewOptions) {
      const part = this.getAttribute("data-project-setup-part");
      if (part) {
        const opts = typeof arg === "object" && arg !== null ? arg : undefined;
        scrolledCalls.push({ part, behavior: opts?.behavior, block: opts?.block });
      }
    };

    const mock = createMockClient();
    mock.provider.accounts = {
      ...mock.provider.accounts,
      cmux: mockCmuxAccount.signedIn,
    };
    const store = new SettingsStore(mock.client);
    await store.start();

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      store.dispose();
      mock.close();
      HTMLElement.prototype.scrollIntoView = origScrollIntoView;
      await env.restore();
    };

    const renderWithFocus = (focus: string) => (
      <QueryClientProvider client={store.queryClient}>
        <SettingsContext.Provider value={{ store, router: {} as never }}>
          <UiProvider container={mount}>
            <EnvironmentsSetup title="Projects & Setup" focus={focus} />
          </UiProvider>
        </SettingsContext.Provider>
      </QueryClientProvider>
    );

    // Mount on the project subpage and wait for the environment editor draft/original to load.
    await act(async () => {
      root = createRoot(mount);
      root.render(renderWithFocus("env_0000000000000000000000e2"));
      for (let i = 0; i < 40 && !mount.querySelector('[data-project-setup-part="network"]'); i += 1) {
        await new Promise<void>((resolve) => queueMicrotask(resolve));
      }
    });
    expect(mount.querySelector('[data-project-setup-part="network"]')).not.toBeNull();

    // Deep-linking to the network section inside flushSync runs useLayoutEffect synchronously before paint
    // (a passive useEffect would NOT have run when flushSync returns).
    scrolledCalls.length = 0;
    let scrolledBeforePassiveEffect = false;
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      flushSync(() => {
        root!.render(renderWithFocus("env_0000000000000000000000e2-network"));
      });
      scrolledBeforePassiveEffect = scrolledCalls.some(
        (call) => call.part === "network" && call.behavior === "instant" && call.block === "start",
      );
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(scrolledBeforePassiveEffect).toBe(true);
  });
});
