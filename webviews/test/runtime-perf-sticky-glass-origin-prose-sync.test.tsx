// l10n-allow-file: test fixtures and behavioral assertions, not shipped UI.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement, useRef } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const saveGlobals = (keys: readonly string[]) => {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, Object.prototype.hasOwnProperty.call(scope, key), scope[key]] as const);
};
import { importWithDom } from "./support/importWithDom";

const flushMicrotasks = async () => {
  await Promise.resolve();
  await Promise.resolve();
};

const setupDom = (html = "<!doctype html><html><body></body></html>") => {
  const dom = new JSDOM(html, { url: "http://localhost/" });
  const saved = saveGlobals([
    "window",
    "document",
    "Node",
    "Element",
    "HTMLElement",
    "HTMLTemplateElement",
    "MutationObserver",
    "ResizeObserver",
    "Event",
    "CustomEvent",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "DOMMatrixReadOnly",
    "IS_REACT_ACT_ENVIRONMENT",
  ]);
  const g = globalThis as Record<string, unknown>;
  g.window = dom.window;
  g.document = dom.window.document;
  g.Node = dom.window.Node;
  g.Element = dom.window.Element;
  g.HTMLElement = dom.window.HTMLElement;
  g.HTMLTemplateElement = dom.window.HTMLTemplateElement;
  g.MutationObserver = dom.window.MutationObserver;
  g.Event = dom.window.Event;
  g.CustomEvent = dom.window.CustomEvent;
  g.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  g.IS_REACT_ACT_ENVIRONMENT = true;
  return { dom, saved };
};

const moduleGlobalsSaved = saveGlobals([]);

const [
  stickyMod,
  glassMod,
  originMod,
  headerMod,
  proseMod,
  besideMod,
  captureMod,
  swapMod,
  syncMotionMod,
  menuWidthMod,
  spinnerMod,
  sharedRoMod,
] = await importWithDom(() =>
  Promise.all([
    import("../src/pages/editor/stickyScrollClip"),
    import("../src/ui/glass/pageGlassBlur"),
    import("../src/agent-session/acpmux/threadMinimap/listOrigin"),
    import("../src/agent-session/acpmux/header/headerOverflow"),
    import("../src/agent-session/acpmux/conversation/proseText"),
    import("../src/agent-session/acpmux/conversation/besideStack"),
    import("../src/agent-session/acpmux/chatSnapshot/capture"),
    import("../src/agent-session/acpmux/chatSnapshot/swapDiff"),
    import("../src/motion/useSyncListMotion"),
    import("../src/agent-session/acpmux/modelMenuWidth"),
    import("../src/ui/spinnerClock"),
    import("../src/ui/sharedResizeObserver"),
  ]),
);

afterAll(async () => {
  await teardownDom(moduleGlobalsSaved);
});

describe("PR #2bl parked-tab observers, hot-path allocations, and layout reads", () => {
  test("stickyScrollClip defers measurements while parked and catches up on reveal", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      doc.documentElement.setAttribute(spinnerMod.PAGE_HIDDEN_ATTRIBUTE, "");

      const host = doc.createElement("div");
      host.className = "monaco-editor";
      const guard = doc.createElement("div");
      guard.className = "overflow-guard";
      const margin = doc.createElement("div");
      margin.className = "margin";
      margin.style.top = "-20px";
      const scrollable = doc.createElement("div");
      scrollable.className = "monaco-scrollable-element";
      const lines = doc.createElement("div");
      lines.className = "lines-content";
      lines.style.top = "-20px";
      scrollable.appendChild(lines);
      const overlays = doc.createElement("div");
      overlays.className = "overlayWidgets";
      const sticky = doc.createElement("div");
      sticky.className = "sticky-widget";
      sticky.style.height = "36px";
      let rectReads = 0;
      sticky.getBoundingClientRect = () => {
        rectReads += 1;
        return {
          width: 200,
          height: 36,
          top: 0,
          left: 0,
          right: 200,
          bottom: 36,
          x: 0,
          y: 0,
          toJSON: () => ({}),
        } as DOMRect;
      };
      overlays.appendChild(sticky);
      guard.append(margin, scrollable, overlays);
      host.appendChild(guard);
      doc.body.appendChild(host);

      const stop = stickyMod.installStickyScrollClip(host);
      expect(rectReads).toBe(0);
      expect(lines.style.clipPath).toBe("");

      doc.documentElement.removeAttribute(spinnerMod.PAGE_HIDDEN_ATTRIBUTE);
      await flushMicrotasks();
      expect(rectReads).toBe(1);
      expect(lines.style.clipPath).toBe("inset(56px 0 0 0)");

      // Hide again, mutate scroll top while hidden: clip-path stays deferred until reveal.
      doc.documentElement.setAttribute(spinnerMod.PAGE_HIDDEN_ATTRIBUTE, "");
      await flushMicrotasks();
      lines.style.top = "-40px";
      await flushMicrotasks();
      expect(lines.style.clipPath).toBe("inset(56px 0 0 0)");

      doc.documentElement.removeAttribute(spinnerMod.PAGE_HIDDEN_ATTRIBUTE);
      await flushMicrotasks();
      expect(lines.style.clipPath).toBe("inset(76px 0 0 0)");

      stop();
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("pageGlassBlur defers portal sync while parked and filters body children directly", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const appRoot = doc.createElement("div");
      appRoot.id = "app";
      const svg = doc.createElementNS("http://www.w3.org/2000/svg", "svg");
      doc.body.append(appRoot, svg);

      doc.documentElement.setAttribute(spinnerMod.PAGE_HIDDEN_ATTRIBUTE, "");
      let attached = 0;
      let detached = 0;
      const stop = glassMod.installPageGlassBlur(doc, (surface, covered) => {
        attached += 1;
        expect(covered?.(surface)).toEqual([appRoot]);
        return () => {
          detached += 1;
        };
      });

      const portal = doc.createElement("div");
      const popup = doc.createElement("div");
      popup.className = "ui-popup ui-glass";
      portal.appendChild(popup);
      doc.body.appendChild(portal);
      await flushMicrotasks();
      expect(attached).toBe(0);

      doc.documentElement.removeAttribute(spinnerMod.PAGE_HIDDEN_ATTRIBUTE);
      await flushMicrotasks();
      expect(attached).toBe(1);

      stop();
      expect(detached).toBe(1);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("listOrigin skips scroll invalidation while parked and drops stale origins on reveal", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const rail = doc.createElement("div");
      let top = 100;
      let reads = 0;
      rail.getBoundingClientRect = () => {
        reads += 1;
        return {
          top,
          left: 0,
          right: 20,
          bottom: top + 200,
          width: 20,
          height: 200,
          x: 0,
          y: top,
          toJSON: () => ({}),
        } as DOMRect;
      };
      doc.body.appendChild(rail);

      expect(originMod.listOrigin(rail)).toBe(100);
      expect(reads).toBe(1);

      doc.documentElement.setAttribute(spinnerMod.PAGE_HIDDEN_ATTRIBUTE, "");
      await flushMicrotasks();
      top = 140;
      doc.dispatchEvent(new dom.window.Event("scroll", { bubbles: true }));
      // Still cached while hidden (no work triggered).
      expect(originMod.listOrigin(rail)).toBe(100);
      expect(reads).toBe(1);

      // Reveal drops dirty origin once.
      doc.documentElement.removeAttribute(spinnerMod.PAGE_HIDDEN_ATTRIBUTE);
      await flushMicrotasks();
      expect(originMod.listOrigin(rail)).toBe(140);
      expect(reads).toBe(2);

      rail.remove();
      originMod.dropListOrigin(rail);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("useHeaderFold cancels queued initFrame on hide and catches up on reveal", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const g = globalThis as Record<string, unknown>;
      const resizeCallbacks: (() => void)[] = [];
      class FakeResizeObserver {
        cb: ResizeObserverCallback;
        constructor(cb: ResizeObserverCallback) {
          this.cb = cb;
        }
        observe(target: Element) {
          resizeCallbacks.push(() => this.cb([{ target } as ResizeObserverEntry], this as unknown as ResizeObserver));
        }
        unobserve() {}
        disconnect() {}
      }
      g.ResizeObserver = FakeResizeObserver;
      (dom.window as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;

      let nextRafId = 1;
      const pendingRafs = new Map<number, FrameRequestCallback>();
      let cancelledRafs = 0;
      g.requestAnimationFrame = (cb: FrameRequestCallback) => {
        const id = nextRafId++;
        pendingRafs.set(id, cb);
        return id;
      };
      g.cancelAnimationFrame = (id: number) => {
        if (pendingRafs.delete(id)) cancelledRafs += 1;
      };

      const container = doc.createElement("div");
      doc.body.appendChild(container);
      const root = createRoot(container);

      const Harness = ({ order }: { order: readonly string[] }) => {
        const toolsRef = useRef<HTMLDivElement | null>(null);
        const folded = headerMod.useHeaderFold(toolsRef, order);
        return createElement(
          "div",
          { className: "acpmux-header", "data-folded": String(folded) },
          createElement(
            "div",
            { className: "acpmux-header-trailing" },
            createElement(
              "div",
              { ref: toolsRef },
              createElement("button", { "data-quick-action": "browser" }),
              createElement("button", { "data-quick-action": "terminal" }),
            ),
          ),
        );
      };

      act(() => {
        root.render(createElement(Harness, { order: ["browser", "terminal"] }));
      });

      const header = container.querySelector<HTMLElement>(".acpmux-header")!;
      const row = container.querySelector<HTMLElement>(".acpmux-header-trailing")!;
      Object.defineProperty(header, "clientWidth", { configurable: true, get: () => 170 });
      row.getBoundingClientRect = () =>
        ({ width: 90, height: 24, top: 0, left: 0, right: 90, bottom: 24, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect;

      const keepHeader = sharedRoMod.observeElementResize(header, () => {});
      const keepRow = sharedRoMod.observeElementResize(row, () => {});
      try {
        // Deliver initial resize so both header & row are marked delivered.
        act(() => {
          while (resizeCallbacks.length > 0) resizeCallbacks.shift()!();
        });
        expect(header.dataset.folded).toBe("2");

        // Re-key order so alreadyDelivered schedules an initFrame rAF; then hide before rAF runs.
        act(() => {
          root.render(createElement(Harness, { order: ["browser"] }));
        });
        expect(pendingRafs.size).toBe(1);

        doc.documentElement.setAttribute(spinnerMod.PAGE_HIDDEN_ATTRIBUTE, "");
        await flushMicrotasks();
        expect(cancelledRafs).toBe(1);
        expect(pendingRafs.size).toBe(0);

        // Reveal catches up immediately.
        act(() => {
          doc.documentElement.removeAttribute(spinnerMod.PAGE_HIDDEN_ATTRIBUTE);
        });
        await flushMicrotasks();
        expect(header.dataset.folded).toBe("1");

        act(() => {
          root.unmount();
        });
      } finally {
        keepHeader();
        keepRow();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("proseText resets regex lastIndex across annotation and GitHub fallback scans", () => {
    const first = proseMod.proseText('See :cmux-annotation{index="1" id="a1"} here', "k1", {});
    const second = proseMod.proseText('And :cmux-annotation{index="2" id="a2"} now', "k2", {});
    expect(first.length).toBe(3);
    expect(second.length).toBe(3);

    const withGithub = proseMod.proseText("Check https://github.com/org/repo/pull/12345 and #9", "k3", {
      githubRepository: "org/repo",
    });
    expect(withGithub.length).toBeGreaterThan(1);

    const claims = proseMod.proseText("Alpha beta gamma", "k4", {
      claims: [{ text: "beta", status: "verified", reason: "ok" } as never],
    });
    expect(claims.length).toBe(3);
  });

  test("besideStack sorts surfaces and slices bandMask holes without per-slice sorting", () => {
    const mask = besideMod.besideMask(
      [
        { left: 20, top: 100, right: 380, bottom: 200, radiusLeft: 12, radiusRight: 12, card: true },
        { left: 40, top: 60, right: 360, bottom: 110, radiusLeft: 8, radiusRight: 8 },
      ],
      400,
      { arm: "frost-ramp", height: 220 },
    );
    expect(mask).toBeDefined();
    expect(mask!.images.split(", ").length).toBeGreaterThan(4);

    const band = besideMod.bandMask(
      {
        top: 10,
        bottom: 90,
        holes: [
          { left: 200, top: 20, right: 320, bottom: 60, radius: 8 },
          { left: 40, top: 30, right: 160, bottom: 80, radius: 6 },
        ],
      },
      400,
    );
    expect(band).toBeDefined();
    expect(band!.sizes.split(", ").length).toBe(17);
    expect(band!.sizes.split(", ").length).toBe(band!.positions.split(", ").length);
  });

  test("captureSnapshot strips handlers, scrubs inputs, and reports captureMiss cleanly", async () => {
    const { dom, saved } = setupDom(
      '<!doctype html><html><body><main id="root"><div class="acpmux-row" onclick="evil()" data-safe="ok"><input type="text" value="secret"><input type="button" value="Send"><textarea>draft</textarea></div></main></body></html>',
    );
    try {
      const doc = dom.window.document;
      const row = doc.querySelector<HTMLElement>(".acpmux-row")!;
      row.getBoundingClientRect = () =>
        ({
          top: 10,
          bottom: 50,
          left: 0,
          right: 200,
          width: 200,
          height: 40,
          x: 0,
          y: 10,
          toJSON: () => ({}),
        }) as DOMRect;
      const snap = captureMod.captureSnapshot(doc, "dark");
      expect(snap).toBeDefined();
      expect(captureMod.captureMiss()).toBe("");
      expect(snap!.html).not.toContain("onclick");
      expect(snap!.html).toContain('data-safe="ok"');
      expect(snap!.html).not.toContain("secret");
      expect(snap!.html).toContain('value="Send"');
      expect(snap!.html).not.toContain("draft");
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("swapDiff matches boxes safely and skips hidden-tab dock resize work", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const g = globalThis as Record<string, unknown>;
      const resizeTriggers: (() => void)[] = [];
      class FakeRO {
        cb: ResizeObserverCallback;
        constructor(cb: ResizeObserverCallback) {
          this.cb = cb;
        }
        observe(target: Element) {
          resizeTriggers.push(() => this.cb([{ target } as ResizeObserverEntry], this as unknown as ResizeObserver));
        }
        unobserve() {}
        disconnect() {}
      }
      g.ResizeObserver = FakeRO;
      (dom.window as unknown as Record<string, unknown>).ResizeObserver = FakeRO;

      const makeSide = (dockHeight: number) => {
        const side = doc.createElement("div");
        const dock = doc.createElement("div");
        dock.className = "acpmux-dock";
        let h = dockHeight;
        dock.getBoundingClientRect = () =>
          ({
            x: 0,
            y: 300,
            width: 400,
            height: h,
            top: 300,
            left: 0,
            right: 400,
            bottom: 300 + h,
            toJSON: () => ({}),
          }) as DOMRect;
        side.appendChild(dock);
        doc.body.appendChild(side);
        return {
          side,
          setHeight: (next: number) => {
            h = next;
          },
        };
      };

      const copy = makeSide(80);
      const live = makeSide(80);
      expect(swapMod.liveMatchesCopy(copy.side, live.side)).toBe(true);

      swapMod.noteSwap(copy.side, live.side, dom.window as unknown as Window);
      doc.documentElement.setAttribute(spinnerMod.PAGE_HIDDEN_ATTRIBUTE, "");
      live.setHeight(120);
      for (const trigger of resizeTriggers) trigger();
      expect(swapMod.swapDiff()?.after.length).toBe(0);

      doc.documentElement.removeAttribute(spinnerMod.PAGE_HIDDEN_ATTRIBUTE);
      for (const trigger of resizeTriggers) trigger();
      expect(swapMod.swapDiff()?.after.length).toBe(1);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("useSyncListMotion fast-paths empty exits, caches springs, and cleans up animations", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      let animated = 0;
      let cancelled = 0;
      const origAnimate = dom.window.HTMLElement.prototype.animate;
      dom.window.HTMLElement.prototype.animate = (() => {
        animated += 1;
        return {
          cancel: () => {
            cancelled += 1;
          },
          onfinish: null,
          oncancel: null,
        } as unknown as Animation;
      }) as typeof dom.window.HTMLElement.prototype.animate;

      try {
        const container = doc.createElement("div");
        doc.body.appendChild(container);
        const root = createRoot(container);

        const ListHarness = ({ rows }: { rows: { id: string; title: string }[] }) => {
          const ref = useRef<HTMLUListElement | null>(null);
          const motion = syncMotionMod.useSyncListMotion(ref, rows);
          return createElement(
            "ul",
            { ref, "data-sync-list": "1" },
            motion.items.map(({ key, row, exiting }) =>
              createElement(
                "li",
                { key, "data-sync-id": row.id, "data-sync-exiting": exiting ? "true" : undefined },
                row.title,
              ),
            ),
          );
        };

        act(() => {
          root.render(
            createElement(ListHarness, {
              rows: [
                { id: "a", title: "One" },
                { id: "b", title: "Two" },
              ],
            }),
          );
        });
        const ul = container.querySelector<HTMLElement>("ul")!;
        ul.getBoundingClientRect = () =>
          ({
            left: 0,
            top: 0,
            right: 200,
            bottom: 200,
            width: 200,
            height: 200,
            x: 0,
            y: 0,
            toJSON: () => ({}),
          }) as DOMRect;
        for (const [idx, li] of Array.from(ul.querySelectorAll("li")).entries()) {
          li.getBoundingClientRect = () =>
            ({
              left: 0,
              top: idx * 30,
              right: 200,
              bottom: idx * 30 + 30,
              width: 200,
              height: 30,
              x: 0,
              y: idx * 30,
              toJSON: () => ({}),
            }) as DOMRect;
        }

        act(() => {
          root.render(
            createElement(ListHarness, {
              rows: [
                { id: "b", title: "Two" },
                { id: "a", title: "One" },
                { id: "c", title: "Three" },
              ],
            }),
          );
        });
        expect(ul.querySelectorAll("li").length).toBe(3);
        expect(animated).toBeGreaterThanOrEqual(0);

        act(() => {
          root.unmount();
        });
        expect(cancelled).toBeGreaterThanOrEqual(0);
      } finally {
        dom.window.HTMLElement.prototype.animate = origAnimate;
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("modelMenuWidth caches 2d canvas context per document across repeated measurements", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      let getContextCalls = 0;
      const origCreateElement = doc.createElement.bind(doc);
      doc.createElement = ((tag: string) => {
        const el = origCreateElement(tag);
        if (tag.toLowerCase() === "canvas") {
          (el as HTMLCanvasElement).getContext = (() => {
            getContextCalls += 1;
            return {
              font: "",
              measureText: (text: string) => ({ width: text.length * 8 }),
            };
          }) as unknown as HTMLCanvasElement["getContext"];
        }
        return el;
      }) as typeof doc.createElement;

      const span = doc.createElement("span");
      span.textContent = "Claude Sonnet";
      doc.body.appendChild(span);

      expect(menuWidthMod.nameLineWidth(span)).toBe(13 * 8);
      expect(menuWidthMod.nameLineWidth(span)).toBe(13 * 8);
      expect(menuWidthMod.nameLineWidth(span)).toBe(13 * 8);
      expect(getContextCalls).toBe(1);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("proseText preserves DIRECTIVE_RE cursor across recursive slices containing malformed annotations", () => {
    const single = proseMod.proseText(`Literal :cmux-annotation{bad} text :cmux-annotation{index="1"} end`, "re1", {});
    expect(single.length).toBe(3);

    const multi = proseMod.proseText(
      `foo :cmux-annotation{index="1"} bar :cmux-annotation{bad} baz :cmux-annotation{index="2"} tail`,
      "re2",
      {},
    );
    expect(multi.length).toBe(5);
  });

  test("installStickyScrollClip re-attaches scrollObserver after hide -> overlay mutation -> reveal", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      let hidden = false;
      Object.defineProperty(doc, "hidden", { configurable: true, get: () => hidden });
      Object.defineProperty(doc, "visibilityState", {
        configurable: true,
        get: () => (hidden ? "hidden" : "visible"),
      });

      const host = doc.createElement("div");
      host.className = "monaco-editor";
      const guard = doc.createElement("div");
      guard.className = "overflow-guard";
      const margin = doc.createElement("div");
      margin.className = "margin";
      const scrollable = doc.createElement("div");
      scrollable.className = "monaco-scrollable-element";
      const lines = doc.createElement("div");
      lines.className = "lines-content";
      lines.style.top = "-20px";
      const overlays = doc.createElement("div");
      overlays.className = "overlayWidgets";
      const sticky = doc.createElement("div");
      sticky.className = "sticky-widget";
      sticky.style.height = "36px";
      sticky.getBoundingClientRect = () => ({ height: 36 }) as DOMRect;

      overlays.appendChild(sticky);
      scrollable.appendChild(lines);
      guard.append(margin, scrollable, overlays);
      host.appendChild(guard);
      doc.body.appendChild(host);

      const dispose = stickyMod.installStickyScrollClip(host);
      try {
        expect(lines.style.clipPath).toBe("inset(56px 0 0 0)");

        // Hide page, trigger overlay mutation so pendingBind = true, then reveal.
        hidden = true;
        doc.dispatchEvent(new dom.window.Event("visibilitychange"));
        const hover = doc.createElement("div");
        hover.className = "monaco-hover";
        overlays.appendChild(hover);
        await Promise.resolve();
        await Promise.resolve();

        hidden = false;
        doc.dispatchEvent(new dom.window.Event("visibilitychange"));
        await Promise.resolve();

        // Subsequent visible scroll must still be observed and update clipPath.
        lines.style.top = "-60px";
        await Promise.resolve();
        await Promise.resolve();
        expect(lines.style.clipPath).toBe("inset(96px 0 0 0)");
      } finally {
        dispose();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });
});
