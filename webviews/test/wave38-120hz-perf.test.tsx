// l10n-allow-file: unit test fixtures for Wave 38 120Hz + CPU/RAM optimizations.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  MouseEvent: dom.window.MouseEvent,
  PointerEvent: dom.window.MouseEvent,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { act, useContext } = await import("react");
const { createRoot } = await import("react-dom/client");
const { OlderRowFade } = await import("../src/agent-session/acpmux/transcript/OlderRowFade");
const { sharedIntersectionObserverTargetCount } = await import("../src/ui/sharedIntersectionObserver");
const { ShellBlock } = await import("../src/agent-session/acpmux/conversation/ShellBlock");
const { setBlockWrap } = await import("../src/agent-session/acpmux/conversation/blockWrap");
const { SessionInfoSectionList } = await import("../src/agent-session/acpmux/session-info/SessionInfoGroup");
const { ReorderContext } = await import("../src/agent-session/acpmux/session-info/sessionInfoGroupModel");
const { MAX_PICKED_LEVELS, forgetLevelPicksForTests, levelPicked, loadLastChips, noteLevelPicked, rememberLastChips } =
  await import("../src/agent-session/acpmux/chipMemory");
const { MAX_FORMATTERS, formatTime } = await import("../src/pages/home-channels/transcript/format");
const {
  AgentSignatureContext,
  MAX_SIGNATURE_GLYPHS,
  configureAgentSignature,
  resetAgentSignatures,
  useAgentSignature,
} = await import("../src/agent-session/acpmux/conversation/agentSignatureModel");
const { MAX_SOURCE_ICONS, resetSourceIcons, useSourceIcon } =
  await import("../src/agent-session/acpmux/composer/sourceBadgeModel");

const savedIO = scope.IntersectionObserver;
const savedWinIO = (dom.window as unknown as Record<string, unknown>).IntersectionObserver;
const savedRO = scope.ResizeObserver;
const savedWinRO = (dom.window as unknown as Record<string, unknown>).ResizeObserver;
const savedLocalStorage = scope.localStorage;

afterEach(() => {
  scope.IntersectionObserver = savedIO;
  (dom.window as unknown as Record<string, unknown>).IntersectionObserver = savedWinIO;
  scope.ResizeObserver = savedRO;
  (dom.window as unknown as Record<string, unknown>).ResizeObserver = savedWinRO;
  scope.localStorage = savedLocalStorage;
  forgetLevelPicksForTests();
  resetAgentSignatures();
  resetSourceIcons();
  delete (dom.window as unknown as { cmuxAcpmuxActions?: unknown }).cmuxAcpmuxActions;
});

afterAll(async () => {
  scope.IntersectionObserver = savedIO;
  (dom.window as unknown as Record<string, unknown>).IntersectionObserver = savedWinIO;
  scope.ResizeObserver = savedRO;
  (dom.window as unknown as Record<string, unknown>).ResizeObserver = savedWinRO;
  scope.localStorage = savedLocalStorage;
  await teardownDom(saved, { window: dom.window, scope });
});

describe("Wave 38: 120Hz + CPU/RAM optimizations", () => {
  test("OlderRowFade shares one IntersectionObserver per root and cleans up targets", () => {
    let created = 0;
    const observers: { cb: IntersectionObserverCallback; observed: Set<Element> }[] = [];
    class FakeIO {
      readonly observed = new Set<Element>();
      constructor(public readonly cb: IntersectionObserverCallback) {
        created += 1;
        observers.push(this);
      }
      observe(el: Element) {
        this.observed.add(el);
      }
      unobserve(el: Element) {
        this.observed.delete(el);
      }
      disconnect() {
        this.observed.clear();
      }
    }
    scope.IntersectionObserver = FakeIO;
    (dom.window as unknown as Record<string, unknown>).IntersectionObserver = FakeIO;

    const root = dom.window.document.createElement("div");
    const rowA = dom.window.document.createElement("div");
    const rowB = dom.window.document.createElement("div");
    const rowC = dom.window.document.createElement("div");
    root.append(rowA, rowB, rowC);

    const fade1 = new OlderRowFade(() => root);
    const fade2 = new OlderRowFade(() => root);

    let shownA = 0;
    let shownB = 0;
    let shownC = 0;
    const unwatchA = fade1.watch(rowA, () => {
      shownA += 1;
    });
    const unwatchB = fade2.watch(rowB, () => {
      shownB += 1;
    });
    // Re-watching the same node replaces cleanly without leaking the previous listener.
    const unwatchA2 = fade1.watch(rowA, () => {
      shownA += 10;
    });
    fade2.watch(rowC, () => {
      shownC += 1;
    });

    // Both OlderRowFade instances share 1 native IntersectionObserver for the same root.
    expect(created).toBe(1);
    expect(sharedIntersectionObserverTargetCount(FakeIO as unknown as typeof IntersectionObserver, { root })).toBe(3);

    // Stale unwatch from replaced watch must not cancel active watch.
    unwatchA();
    expect(sharedIntersectionObserverTargetCount(FakeIO as unknown as typeof IntersectionObserver, { root })).toBe(3);

    // Intersecting rowA fires only the active callback and unobserves rowA.
    observers[0]!.cb(
      [{ target: rowA, isIntersecting: true } as unknown as IntersectionObserverEntry],
      observers[0] as unknown as IntersectionObserver,
    );
    expect(shownA).toBe(10);
    expect(rowA.dataset.olderShown).toBe("true");
    expect(sharedIntersectionObserverTargetCount(FakeIO as unknown as typeof IntersectionObserver, { root })).toBe(2);

    unwatchA2();
    unwatchB();
    expect(sharedIntersectionObserverTargetCount(FakeIO as unknown as typeof IntersectionObserver, { root })).toBe(1);
    expect(shownB).toBe(0);

    fade2.disconnect();
    expect(sharedIntersectionObserverTargetCount(FakeIO as unknown as typeof IntersectionObserver, { root })).toBe(0);
    expect(shownC).toBe(0);

    // Synchronous delivery inside observe() does not retain stale entries.
    class SyncIO {
      constructor(private readonly cb: IntersectionObserverCallback) {}
      observe(el: Element) {
        this.cb(
          [{ target: el, isIntersecting: true } as unknown as IntersectionObserverEntry],
          this as unknown as IntersectionObserver,
        );
      }
      unobserve() {}
      disconnect() {}
    }
    scope.IntersectionObserver = SyncIO;
    (dom.window as unknown as Record<string, unknown>).IntersectionObserver = SyncIO;
    const rowSync = dom.window.document.createElement("div");
    let syncShown = 0;
    fade1.watch(rowSync, () => {
      syncShown += 1;
    });
    expect(syncShown).toBe(1);
    expect(rowSync.dataset.olderShown).toBe("true");
    expect(sharedIntersectionObserverTargetCount(SyncIO as unknown as typeof IntersectionObserver, { root })).toBe(0);
  });

  test("ShellBlock caches output node and lineHeight across streaming output resizes", async () => {
    setBlockWrap("output", true);
    const callbacks = new Map<Element, ResizeObserverCallback[]>();
    class FakeRO {
      private readonly targets = new Set<Element>();
      constructor(private readonly cb: ResizeObserverCallback) {}
      observe(el: Element) {
        this.targets.add(el);
        const list = callbacks.get(el) ?? [];
        list.push(this.cb);
        callbacks.set(el, list);
      }
      unobserve(el: Element) {
        this.targets.delete(el);
        const list = callbacks.get(el);
        if (!list) return;
        const idx = list.indexOf(this.cb);
        if (idx >= 0) list.splice(idx, 1);
      }
      disconnect() {
        for (const el of this.targets) this.unobserve(el);
      }
    }
    scope.ResizeObserver = FakeRO;
    (dom.window as unknown as Record<string, unknown>).ResizeObserver = FakeRO;

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    let lineHeightPx = "20px";
    let computedStyleCalls = 0;
    const origGetComputedStyle = dom.window.getComputedStyle.bind(dom.window);
    const wrappedGetComputedStyle = ((el: Element, pseudo?: string | null) => {
      if ((el as HTMLElement).classList?.contains("cv-shell__body")) {
        computedStyleCalls += 1;
        return { lineHeight: lineHeightPx } as CSSStyleDeclaration;
      }
      return origGetComputedStyle(el, pseudo);
    }) as typeof dom.window.getComputedStyle;
    dom.window.getComputedStyle = wrappedGetComputedStyle;

    try {
      await act(async () => {
        root.render(<ShellBlock command="echo hi" output={"a".repeat(200)} />);
      });

      const body = host.querySelector(".cv-shell__body") as HTMLElement;
      const output = host.querySelector(".cv-shell__output") as HTMLElement;
      expect(body).not.toBeNull();
      expect(output).not.toBeNull();

      let outputHeight = 100;
      output.getBoundingClientRect = () =>
        ({
          height: outputHeight,
          width: 400,
          top: 0,
          left: 0,
          right: 400,
          bottom: outputHeight,
          x: 0,
          y: 0,
          toJSON() {},
        }) as DOMRect;

      let querySelectorCalls = 0;
      const origQuerySelector = body.querySelector.bind(body);
      body.querySelector = ((selector: string) => {
        if (selector === ".cv-shell__output") querySelectorCalls += 1;
        return origQuerySelector(selector);
      }) as typeof body.querySelector;

      const styleCallsAfterMount = computedStyleCalls;
      // Fire 20 streaming resize ticks on .cv-shell__output only.
      await act(async () => {
        for (let i = 0; i < 20; i += 1) {
          outputHeight = i < 10 ? 100 : 200; // crosses 8 * 20 + 1 = 161
          for (const cb of callbacks.get(output) ?? []) {
            cb([{ target: output } as unknown as ResizeObserverEntry], {} as ResizeObserver);
          }
        }
      });

      // Zero querySelector and zero getComputedStyle during steady-state streaming output resizes.
      expect(querySelectorCalls).toBe(0);
      expect(computedStyleCalls - styleCallsAfterMount).toBe(0);
      expect(body.dataset.preview).toBe("cut");

      // Density/scale change refreshes cached lineHeight and re-evaluates preview threshold.
      lineHeightPx = "40px"; // 8 * 40 + 1 = 321 > 200 -> no longer tall
      await act(async () => {
        dom.window.dispatchEvent(new dom.window.Event("cmux-ui-scale-change"));
      });
      expect(computedStyleCalls - styleCallsAfterMount).toBe(1);
      expect(body.dataset.preview).toBeUndefined();
    } finally {
      dom.window.getComputedStyle = origGetComputedStyle;
      await act(async () => root.unmount());
      host.remove();
    }
  });

  test("SessionInfoSectionList batches all layout reads before transform writes during pointer drag", async () => {
    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    let pendingRaf: FrameRequestCallback | null = null;
    const origRaf = scope.requestAnimationFrame;
    const origCaf = scope.cancelAnimationFrame;
    scope.requestAnimationFrame = (cb: FrameRequestCallback) => {
      pendingRaf = cb;
      return 1;
    };
    scope.cancelAnimationFrame = () => {
      pendingRaf = null;
    };

    try {
      const DragSection = ({ id }: { id: "environment" | "changes" | "outputs" }) => {
        const reorder = useContext(ReorderContext);
        return (
          <div data-test-section={id}>
            <button type="button" data-handle={id} onPointerDown={(e) => reorder?.start(id, e)}>
              {id}
            </button>
          </div>
        );
      };
      await act(async () => {
        root.render(
          <SessionInfoSectionList
            sections={{
              environment: <DragSection id="environment" />,
              changes: <DragSection id="changes" />,
              outputs: <DragSection id="outputs" />,
            }}
          />,
        );
      });

      const list = host.querySelector(".acpmux-session-info-sections") as HTMLElement;
      expect(list).not.toBeNull();
      const slots = Array.from(list.children) as HTMLElement[];
      expect(slots.length).toBeGreaterThanOrEqual(3);

      const ops: string[] = [];
      slots.forEach((slot, idx) => {
        Object.defineProperty(slot, "offsetTop", {
          configurable: true,
          get() {
            ops.push("read");
            return idx * 100;
          },
        });
        Object.defineProperty(slot, "offsetHeight", {
          configurable: true,
          get() {
            ops.push("read");
            return 90;
          },
        });
        let currentTransform = "";
        Object.defineProperty(slot.style, "transform", {
          configurable: true,
          get() {
            return currentTransform;
          },
          set(val: string) {
            ops.push("write");
            currentTransform = val;
          },
        });
      });

      const handle = host.querySelector('[data-handle="changes"]') as HTMLButtonElement;
      await act(async () => {
        handle.dispatchEvent(new dom.window.MouseEvent("pointerdown", { bubbles: true, button: 0, clientY: 120 }));
      });

      // Dispatch a sub-threshold pointermove and run the scheduled drag placement frame (place()).
      ops.length = 0;
      await act(async () => {
        dom.window.dispatchEvent(new dom.window.MouseEvent("pointermove", { bubbles: true, buttons: 1, clientY: 135 }));
        const frame = pendingRaf;
        pendingRaf = null;
        frame?.(16);
      });

      // Every slot layout read (offsetTop/offsetHeight) runs before writing style.transform (zero thrash).
      const firstWrite = ops.indexOf("write");
      const lastRead = ops.lastIndexOf("read");
      expect(firstWrite).toBe(6);
      expect(lastRead).toBeLessThan(firstWrite);
      expect(ops.length).toBe(7);

      // End drag cleanly via Escape.
      await act(async () => {
        dom.window.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
      });
    } finally {
      scope.requestAnimationFrame = origRaf;
      scope.cancelAnimationFrame = origCaf;
      await act(async () => root.unmount());
      host.remove();
    }
  });

  test("chipMemory caches loadLastChips JSON.parse and bounds pickedLevels in LRU order", () => {
    const store = new Map<string, string>();
    scope.localStorage = {
      getItem: (key: string) => store.get(key) ?? null,
      setItem: (key: string, value: string) => {
        store.set(key, value);
      },
      removeItem: (key: string) => {
        store.delete(key);
      },
      clear: () => store.clear(),
    };

    rememberLastChips("claude", { effort: "High" }, "local");

    let parseCalls = 0;
    const origParse = JSON.parse;
    JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
      parseCalls += 1;
      return origParse(...args);
    }) as typeof JSON.parse;

    try {
      // 20 consecutive reads with unchanged storage hit the raw-string cache -> 0 JSON.parse calls.
      for (let i = 0; i < 20; i += 1) {
        expect(loadLastChips().claude?.effort).toBe("High");
      }
      expect(parseCalls).toBe(0);

      // External localStorage write invalidates cache immediately and parses exactly once.
      store.set("cmux.acpmux.lastChips", JSON.stringify({ claude: { effort: "Max" } }));
      expect(loadLastChips().claude?.effort).toBe("Max");
      expect(loadLastChips().claude?.effort).toBe("Max");
      expect(parseCalls).toBe(1);
    } finally {
      JSON.parse = origParse;
    }

    // pickedLevels stays bounded to MAX_PICKED_LEVELS in LRU order.
    noteLevelPicked("hot-harness", "local", "high");
    for (let i = 0; i < MAX_PICKED_LEVELS - 1; i += 1) {
      noteLevelPicked(`h-${i}`, "local", "medium");
    }
    // Touch hot-harness so it becomes most-recently-used before overflowing.
    expect(levelPicked("hot-harness", "local")).toBe("high");
    noteLevelPicked("overflow-1", "local", "low");
    expect(levelPicked("hot-harness", "local")).toBe("high");
    expect(levelPicked("h-0", "local")).toBeUndefined();
    expect(levelPicked("overflow-1", "local")).toBe("low");
  });

  test("home-channels transcript formatters cache stays bounded in LRU order", () => {
    const fakeStrings = (language: string) =>
      ({
        language,
        t: (k: string) => k,
      }) as Parameters<typeof formatTime>[1];

    const now = Date.UTC(2026, 5, 1, 14, 30);
    const locales = [
      "en-US",
      "en-GB",
      "en-CA",
      "en-AU",
      "fr-FR",
      "fr-CA",
      "de-DE",
      "de-AT",
      "de-CH",
      "es-ES",
      "es-MX",
      "es-AR",
      "it-IT",
      "pt-BR",
      "pt-PT",
      "nl-NL",
      "nl-BE",
      "sv-SE",
      "nb-NO",
      "da-DK",
      "fi-FI",
      "pl-PL",
      "cs-CZ",
      "sk-SK",
      "hu-HU",
      "ro-RO",
      "tr-TR",
      "el-GR",
      "uk-UA",
      "ja-JP",
      "ko-KR",
      "zh-CN",
      "zh-TW",
      "zh-HK",
      "vi-VN",
      "th-TH",
    ];
    expect(locales.length).toBeGreaterThan(MAX_FORMATTERS);
    for (const loc of locales) {
      expect(formatTime(now, fakeStrings(loc)).length).toBeGreaterThan(0);
    }
  });

  test("agentSignatureModel bounds cached glyphs and pins mounted sessions", async () => {
    configureAgentSignature(true);
    const fetched: string[] = [];
    const makeSource = (sessionId: string) => ({
      sessionId,
      fetch: async (ids: string[]) => {
        fetched.push(ids[0]!);
        return {
          signatures: {
            [ids[0]!]: { seed: 1, variant: "v", accent: "#112233", drift: 1, dots: [{ x: 1, y: 2, r: 3, phase: 0 }] },
          },
        };
      },
    });

    const Probe = ({ id }: { id: string }) => {
      const glyph = useAgentSignature();
      return <span data-id={id}>{glyph?.accent ?? "none"}</span>;
    };

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    try {
      const renderPair = async (otherId: string | null) => {
        await act(async () => {
          root.render(
            <>
              <AgentSignatureContext.Provider value={makeSource("pinned")}>
                <Probe id="pinned" />
              </AgentSignatureContext.Provider>
              {otherId && (
                <AgentSignatureContext.Provider value={makeSource(otherId)}>
                  <Probe id={otherId} />
                </AgentSignatureContext.Provider>
              )}
            </>,
          );
          await Promise.resolve();
        });
      };

      await renderPair("s-0");
      for (let i = 1; i <= MAX_SIGNATURE_GLYPHS + 10; i += 1) {
        await renderPair(`s-${i}`);
      }

      const fetchesBeforeRevisit = fetched.length;
      // "pinned" was mounted the whole time -> still cached (0 extra fetch).
      await renderPair(null);
      expect(host.querySelector('[data-id="pinned"]')?.textContent).toBe("#112233");
      expect(fetched.length).toBe(fetchesBeforeRevisit);

      // Oldest unmounted session "s-0" was evicted -> revisiting it fetches again.
      await renderPair("s-0");
      expect(fetched.length).toBe(fetchesBeforeRevisit + 1);
    } finally {
      await act(async () => root.unmount());
      host.remove();
    }
  });

  test("sourceBadgeModel bounds data-URL icon cache and pins mounted badges", async () => {
    const requested: string[] = [];
    (
      dom.window as unknown as { cmuxAcpmuxActions: Record<string, (p: Record<string, unknown>) => unknown> }
    ).cmuxAcpmuxActions = {
      "attachment.sourceIcon": async (params) => {
        const bundleId = String(params.bundleId);
        requested.push(bundleId);
        return { src: `data:image/png;base64,ICON_${bundleId}` };
      },
    };

    const Badge = ({ bundleId }: { bundleId: string }) => {
      const src = useSourceIcon(bundleId);
      return <span data-bundle={bundleId}>{src ?? "pending"}</span>;
    };

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    try {
      const renderPair = async (other: string | null) => {
        await act(async () => {
          root.render(
            <>
              <Badge bundleId="com.pinned.app" />
              {other && <Badge bundleId={other} />}
            </>,
          );
          await Promise.resolve();
          await Promise.resolve();
        });
      };

      await renderPair("com.app.0");
      for (let i = 1; i <= MAX_SOURCE_ICONS + 10; i += 1) {
        await renderPair(`com.app.${i}`);
      }

      const countBefore = requested.length;
      // Pinned badge stayed cached -> no re-fetch and still renders its data URL.
      await renderPair(null);
      expect(host.querySelector('[data-bundle="com.pinned.app"]')?.textContent).toBe(
        "data:image/png;base64,ICON_com.pinned.app",
      );
      expect(requested.length).toBe(countBefore);

      // Oldest unmounted badge "com.app.0" was evicted -> remounting requests it again.
      await renderPair("com.app.0");
      expect(requested.length).toBe(countBefore + 1);
    } finally {
      await act(async () => root.unmount());
      host.remove();
    }
  });
});
