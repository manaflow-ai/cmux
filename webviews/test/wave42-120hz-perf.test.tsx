// l10n-allow-file: synthetic performance and cache-bound test fixtures, not shipped UI.
// Wave 42 120Hz frame-smoothness & RAM-bound verification:
// - Shared ResizeObserver consolidation + two-phase read-before-write batching across
//   ui/scrollEdges, ui/revealCover, ui/anchor, ui/pointerMenuPosition, ui/glass/lens
// - GlassLens 4x->1x batched readColors() + single-pass ancestor walk in refresh()
// - PointerLight zero-allocation pointermove target updates
// - DepthLayer rAF-coalesced pointermove + cached rect + deduped CSS variable writes
// - DiffToolbar useAnchoredPopover passive, ancestor-filtered, rAF-coalesced repositioning
// - Bounded LRU RAM caches in headerState, restoredDraft, and newChatEntrance
import { afterEach, describe, expect, test } from "bun:test";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM | undefined;
let root: Root | undefined;

function saveGlobals(keys: readonly string[]) {
  for (const key of keys) {
    if (!saved.has(key)) saved.set(key, scope[key]);
  }
}

function installDom(html = "<!doctype html><html><body><div id='root'></div></body></html>") {
  dom = new JSDOM(html, { url: "http://localhost/", pretendToBeVisual: true });
  const win = dom.window as unknown as Window & typeof globalThis;
  saveGlobals([
    "window",
    "document",
    "navigator",
    "Node",
    "Element",
    "HTMLElement",
    "MouseEvent",
    "Event",
    "CustomEvent",
    "Image",
    "ResizeObserver",
    "MutationObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ]);
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    MouseEvent: win.MouseEvent,
    Event: win.Event,
    CustomEvent: win.CustomEvent,
    Image: win.Image,
    MutationObserver: win.MutationObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return { win, doc: win.document };
}

afterEach(async () => {
  if (root) {
    await act(async () => root!.unmount());
    root = undefined;
  }
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

function makeControllableRaf(win: Window & typeof globalThis) {
  let nextId = 1;
  const callbacks = new Map<number, FrameRequestCallback>();
  const requestAnimationFrame = (cb: FrameRequestCallback) => {
    const id = nextId++;
    callbacks.set(id, cb);
    return id;
  };
  const cancelAnimationFrame = (id: number) => {
    callbacks.delete(id);
  };
  win.requestAnimationFrame = requestAnimationFrame;
  win.cancelAnimationFrame = cancelAnimationFrame;
  scope.requestAnimationFrame = requestAnimationFrame;
  scope.cancelAnimationFrame = cancelAnimationFrame;
  return {
    pendingCount: () => callbacks.size,
    flush: (now = 16) => {
      const batch = Array.from(callbacks.values());
      callbacks.clear();
      for (const cb of batch) cb(now);
    },
  };
}

describe("Wave 42: Shared ResizeObserver consolidation & two-phase batching", () => {
  test("scrollEdges, revealCover, anchor, and pointerMenuPosition share one native ResizeObserver per window and batch reads before writes", async () => {
    const { win, doc } = installDom();
    const raf = makeControllableRaf(win);

    type MockROInstance = {
      callback: ResizeObserverCallback;
      targets: Set<Element>;
      disconnected: boolean;
    };
    const instances: MockROInstance[] = [];
    class CountingResizeObserver {
      private readonly rec: MockROInstance;
      constructor(callback: ResizeObserverCallback) {
        this.rec = { callback, targets: new Set(), disconnected: false };
        instances.push(this.rec);
      }
      observe(target: Element) {
        this.rec.targets.add(target);
      }
      unobserve(target: Element) {
        this.rec.targets.delete(target);
      }
      disconnect() {
        this.rec.targets.clear();
        this.rec.disconnected = true;
      }
    }
    win.ResizeObserver = CountingResizeObserver as unknown as typeof ResizeObserver;
    scope.ResizeObserver = CountingResizeObserver;

    const { followScrollEdges } = await import("../src/ui/scrollEdges");
    const { revealControls } = await import("../src/ui/revealCover");
    const { useUiAnchor } = await import("../src/ui/anchor");
    const { usePointerMenuPosition, pointerAnchor } = await import("../src/ui/pointerMenuPosition");

    const ops: string[] = [];
    const stops: Array<() => void> = [];
    const targets: Element[] = [];

    // Mount 10 followScrollEdges scrollers with instrumented reads and writes.
    for (let i = 0; i < 10; i += 1) {
      const scroller = doc.createElement("div");
      doc.body.appendChild(scroller);
      Object.defineProperty(scroller, "scrollHeight", {
        configurable: true,
        get() {
          ops.push(`read:scroll:${i}`);
          return 400;
        },
      });
      Object.defineProperty(scroller, "clientHeight", { configurable: true, value: 100 });
      Object.defineProperty(scroller, "scrollTop", { configurable: true, value: 50 });
      const origToggle = scroller.toggleAttribute.bind(scroller);
      scroller.toggleAttribute = (name: string, force?: boolean) => {
        ops.push(`write:scroll:${i}:${name}`);
        return origToggle(name, force);
      };
      stops.push(followScrollEdges(scroller));
      targets.push(scroller);
    }

    // Mount 10 revealControls rows with instrumented reads and writes.
    for (let i = 0; i < 10; i += 1) {
      const host = doc.createElement("div");
      host.className = "ui-reveal-host";
      const controls = doc.createElement("div");
      host.appendChild(controls);
      doc.body.appendChild(host);
      let width = 48 + i;
      controls.getBoundingClientRect = () => {
        ops.push(`read:reveal:${i}`);
        return {
          x: 0,
          y: 0,
          left: 0,
          top: 0,
          right: width,
          bottom: 24,
          width,
          height: 24,
          toJSON() {},
        } as DOMRect;
      };
      const origSetProp = host.style.setProperty.bind(host.style);
      host.style.setProperty = (prop: string, val: string | null, prio?: string) => {
        ops.push(`write:reveal:${i}:${prop}`);
        origSetProp(prop, val, prio);
      };
      const cleanup = revealControls(controls);
      if (cleanup) stops.push(cleanup);
      targets.push(controls);
      // Change width so next resize wave triggers writes.
      width = 72 + i;
    }

    // Mount useUiAnchor and usePointerMenuPosition in the same window.
    const anchorSource = pointerAnchor(40, 40);
    function OverlayHarness() {
      const btn = useRef<HTMLButtonElement>(null);
      const pop = useRef<HTMLDivElement>(null);
      const menu = useRef<HTMLDivElement>(null);
      const style = useUiAnchor(btn, pop, true);
      usePointerMenuPosition(menu.current, anchorSource);
      return (
        <>
          <button ref={btn} type="button">
            Trigger
          </button>
          <div ref={pop} style={style} />
          <div ref={menu} />
        </>
      );
    }
    const mount = doc.getElementById("root")!;
    root = createRoot(mount);
    await act(async () => root!.render(<OverlayHarness />));

    // All 20+ components share ONE native ResizeObserver instance!
    expect(instances).toHaveLength(1);

    // Clear initial mount ops, change scrollTop so scrollEdges writes on resize too, and fire one wave.
    ops.length = 0;
    for (let i = 0; i < 10; i += 1) {
      Object.defineProperty(targets[i]!, "scrollTop", { configurable: true, value: 0 });
    }
    const entries = targets.map((target) => ({ target }) as unknown as ResizeObserverEntry);
    instances[0]!.callback(entries, instances[0] as unknown as ResizeObserver);

    // Every Phase-1 DOM read must finish BEFORE the very first Phase-2 DOM write (0 write->read thrash).
    const firstWriteIdx = ops.findIndex((op) => op.startsWith("write:"));
    let lastReadIdx = -1;
    for (let i = ops.length - 1; i >= 0; i -= 1) {
      if (ops[i]!.startsWith("read:")) {
        lastReadIdx = i;
        break;
      }
    }
    expect(firstWriteIdx).toBeGreaterThan(0);
    expect(lastReadIdx).toBeGreaterThanOrEqual(0);
    expect(lastReadIdx).toBeLessThan(firstWriteIdx);

    // Unmount everything and verify the single shared ResizeObserver disconnects cleanly.
    for (const stop of stops) stop();
    await act(async () => root!.unmount());
    root = undefined;
    raf.flush();
    expect(instances[0]!.disconnected).toBe(true);
  });
});

describe("Wave 42: GlassLens batched readColors, single-pass refresh, and zero-alloc PointerLight", () => {
  test("PointerLight mutates its target tuple in place across 1000 pointermove events (zero allocations)", async () => {
    const { win, doc } = installDom();
    const { PointerLight } = await import("../src/ui/glass/engine/engineRenderer");
    let moves = 0;
    const light = new PointerLight(() => {
      moves += 1;
    });
    light.attach(doc);

    const internalTargetBefore = (light as unknown as { target: [number, number, number] }).target;
    for (let i = 1; i <= 1000; i += 1) {
      doc.dispatchEvent(new win.MouseEvent("pointermove", { clientX: i, clientY: i * 2 }));
    }
    const internalTargetAfter = (light as unknown as { target: [number, number, number] }).target;

    expect(moves).toBe(1000);
    expect(internalTargetAfter).toBe(internalTargetBefore);
    expect(internalTargetAfter).toEqual([1000, 2000, 1]);
    light.detach();
  });

  test("GlassLens batches readColors in one DOM append (zero interleaved style writes) and walks ancestors once in refresh", async () => {
    const { win, doc } = installDom(
      `<!doctype html><html data-glass="lens"><body>
        <div id="a1" style="opacity:0.9"><div id="a2" style="overflow:hidden;opacity:0.8">
          <div id="a3"><div id="a4"><div id="a5" class="ui-glass"></div></div></div>
        </div></div>
      </body></html>`,
    );
    const raf = makeControllableRaf(win);

    const roInstances: number[] = [];
    class MockRO {
      constructor() {
        roInstances.push(1);
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    win.ResizeObserver = MockRO as unknown as typeof ResizeObserver;
    scope.ResizeObserver = MockRO;

    const fakeGl = {
      VERTEX_SHADER: 0x8b31,
      FRAGMENT_SHADER: 0x8b30,
      COMPILE_STATUS: 0x8b81,
      LINK_STATUS: 0x8b82,
      ARRAY_BUFFER: 0x8892,
      DYNAMIC_DRAW: 0x88e8,
      FLOAT: 0x1406,
      TEXTURE_2D: 0x0de1,
      RGBA: 0x1908,
      UNSIGNED_BYTE: 0x1401,
      LINEAR_MIPMAP_LINEAR: 0x2703,
      LINEAR: 0x2601,
      CLAMP_TO_EDGE: 0x812f,
      TEXTURE_MIN_FILTER: 0x2801,
      TEXTURE_MAG_FILTER: 0x2800,
      TEXTURE_WRAP_S: 0x2802,
      TEXTURE_WRAP_T: 0x2803,
      UNPACK_PREMULTIPLY_ALPHA_WEBGL: 0x9241,
      COLOR_BUFFER_BIT: 0x4000,
      TRIANGLES: 0x0004,
      BLEND: 0x0be2,
      ONE: 1,
      ONE_MINUS_SRC_ALPHA: 0x0303,
      TEXTURE0: 0x84c0,
      drawingBufferWidth: 800,
      drawingBufferHeight: 600,
      createShader: () => ({}),
      shaderSource: () => {},
      compileShader: () => {},
      getShaderParameter: () => true,
      getShaderInfoLog: () => "",
      deleteShader: () => {},
      createProgram: () => ({}),
      attachShader: () => {},
      bindAttribLocation: () => {},
      linkProgram: () => {},
      getProgramParameter: () => true,
      getProgramInfoLog: () => "",
      deleteProgram: () => {},
      useProgram: () => {},
      createBuffer: () => ({}),
      bindBuffer: () => {},
      bufferData: () => {},
      bufferSubData: () => {},
      getAttribLocation: () => 0,
      enableVertexAttribArray: () => {},
      vertexAttribPointer: () => {},
      getUniformLocation: () => ({}),
      createTexture: () => ({}),
      activeTexture: () => {},
      bindTexture: () => {},
      pixelStorei: () => {},
      texImage2D: () => {},
      texParameteri: () => {},
      generateMipmap: () => {},
      enable: () => {},
      blendFunc: () => {},
      viewport: () => {},
      clearColor: () => {},
      clear: () => {},
      uniform1i: () => {},
      uniform1f: () => {},
      uniform2f: () => {},
      uniform3f: () => {},
      uniform4f: () => {},
      drawArrays: () => {},
      getExtension: () => null,
    };
    Object.defineProperty(win.HTMLCanvasElement.prototype, "getContext", {
      configurable: true,
      value(kind: string) {
        if (kind === "2d") return { imageSmoothingQuality: "high", drawImage: () => {} };
        if (kind === "webgl" || kind === "webgl2") return fakeGl;
        return null;
      },
    });
    Object.defineProperty(win.HTMLImageElement.prototype, "naturalWidth", { configurable: true, get: () => 64 });
    Object.defineProperty(win.HTMLImageElement.prototype, "naturalHeight", { configurable: true, get: () => 64 });
    win.HTMLImageElement.prototype.decode = () => Promise.resolve();
    const glassEl = doc.getElementById("a5")!;
    glassEl.getBoundingClientRect = () =>
      ({ x: 10, y: 10, left: 10, top: 10, right: 110, bottom: 50, width: 100, height: 40, toJSON() {} }) as DOMRect;
    doc.getElementById("a2")!.getBoundingClientRect = () =>
      ({ x: 0, y: 0, left: 0, top: 0, right: 400, bottom: 300, width: 400, height: 300, toJSON() {} }) as DOMRect;

    const { installGlassLens } = await import("../src/ui/glass/lens");

    // Track getComputedStyle calls per element and probe mutations during readColors.
    const origGetComputedStyle = win.getComputedStyle.bind(win);
    const styleReadsByNode = new Map<Element, number>();
    let probeMutationAfterRead = 0;
    let sawProbeRead = false;
    const origAppend = doc.documentElement.append.bind(doc.documentElement);
    let probeBoxAppends = 0;
    doc.documentElement.append = (...nodes: (string | Node)[]) => {
      for (const n of nodes) {
        if (n instanceof win.HTMLDivElement && n.children.length === 4) {
          probeBoxAppends += 1;
          sawProbeRead = false;
        }
      }
      return origAppend(...nodes);
    };
    win.getComputedStyle = ((el: Element, pseudo?: string | null) => {
      if (el.tagName === "SPAN" && el.parentElement?.children.length === 4) {
        sawProbeRead = true;
      } else {
        styleReadsByNode.set(el, (styleReadsByNode.get(el) ?? 0) + 1);
      }
      return origGetComputedStyle(el, pseudo);
    }) as typeof win.getComputedStyle;
    const origSetBg = Object.getOwnPropertyDescriptor(win.CSSStyleDeclaration.prototype, "backgroundColor")?.set;
    if (origSetBg) {
      Object.defineProperty(win.CSSStyleDeclaration.prototype, "backgroundColor", {
        configurable: true,
        get: Object.getOwnPropertyDescriptor(win.CSSStyleDeclaration.prototype, "backgroundColor")!.get,
        set(value: string) {
          if (sawProbeRead) probeMutationAfterRead += 1;
          origSetBg.call(this, value);
        },
      });
    }

    installGlassLens(doc);
    const host = win as unknown as { cmuxTheme?: { backdrop(p: unknown): void } };
    host.cmuxTheme?.backdrop({
      image: "data:image/png;base64,iVBORw0KGgo=",
      key: "wave42",
      rect: { x: 0, y: 0, width: 800, height: 600 },
      blur: 0,
      tint: "rgba(10, 20, 30, 0.5)",
    });
    // Let Image.decode() resolve and upload the backdrop texture so measure()/refresh() runs.
    await Promise.resolve();
    await Promise.resolve();

    // Trigger readColors again via cmux-theme and run one measurement frame.
    styleReadsByNode.clear();
    win.dispatchEvent(new win.Event("cmux-theme"));
    raf.flush();

    // readColors appended one batched 4-probe box with zero write-after-read style thrash.
    expect(probeBoxAppends).toBeGreaterThanOrEqual(2);
    expect(probeMutationAfterRead).toBe(0);

    // Every ancestor (a1..a4, body, html) and the glass element itself was read at most ONCE
    // during refresh() instead of twice (clippers walk + effectiveOpacity walk).
    for (const id of ["a5", "a4", "a3", "a2", "a1"]) {
      const node = doc.getElementById(id)!;
      expect(styleReadsByNode.get(node)).toBe(1);
    }
    expect(roInstances).toHaveLength(1);
  });
});

describe("Wave 42: DepthLayer rAF-coalesced pointermove & cached rect", () => {
  test("coalesces 100 pointermove events per frame, reuses cached rect across frames, and invalidates on resize/ancestor scroll", async () => {
    const { win, doc } = installDom(
      "<!doctype html><html><body><div id='scroller'><main id='root'></main></div></body></html>",
    );
    const raf = makeControllableRaf(win);
    win.matchMedia = (() => ({ matches: false })) as never;

    let roCallback: ResizeObserverCallback | undefined;
    class MockRO {
      constructor(cb: ResizeObserverCallback) {
        roCallback = cb;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    win.ResizeObserver = MockRO as unknown as typeof ResizeObserver;
    scope.ResizeObserver = MockRO;

    const mount = doc.getElementById("root")!;
    let rectReads = 0;
    let rectWidth = 200;
    mount.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        x: 0,
        y: 0,
        left: 0,
        top: 0,
        right: rectWidth,
        bottom: 100,
        width: rectWidth,
        height: 100,
        toJSON() {},
      } as DOMRect;
    };

    const { DepthLayer } = await import("../src/ui/motion/DepthLayer");
    root = createRoot(mount);
    await act(async () => root!.render(<DepthLayer look="parallax" />));

    const layer = mount.querySelector<HTMLElement>(".ui-depth")!;
    let setPropertyCalls = 0;
    const origSetProperty = layer.style.setProperty.bind(layer.style);
    layer.style.setProperty = (name: string, value: string | null, priority?: string) => {
      setPropertyCalls += 1;
      origSetProperty(name, value, priority);
    };

    // Burst of 100 pointermove events before frame flush: 0 layout reads, 0 style writes, 1 rAF scheduled.
    for (let i = 1; i <= 100; i += 1) {
      mount.dispatchEvent(new win.MouseEvent("pointermove", { clientX: i * 2, clientY: i, bubbles: true }));
    }
    expect(rectReads).toBe(0);
    expect(setPropertyCalls).toBe(0);
    expect(raf.pendingCount()).toBe(1);

    // Flush frame 1: 1 rect read + 2 property writes (for the latest pointer position 200, 100).
    raf.flush();
    expect(rectReads).toBe(1);
    expect(setPropertyCalls).toBe(2);
    expect(layer.style.getPropertyValue("--ui-depth-x")).toBe("1.000");
    expect(layer.style.getPropertyValue("--ui-depth-y")).toBe("1.000");

    // Frame 2 with identical coordinates: 0 rect reads, 0 redundant setProperty calls!
    mount.dispatchEvent(new win.MouseEvent("pointermove", { clientX: 200, clientY: 100, bubbles: true }));
    raf.flush();
    expect(rectReads).toBe(1);
    expect(setPropertyCalls).toBe(2);

    // Frame 3 with different coordinates: 0 additional rect reads (cached rect reused), 2 style writes.
    mount.dispatchEvent(new win.MouseEvent("pointermove", { clientX: 100, clientY: 50, bubbles: true }));
    raf.flush();
    expect(rectReads).toBe(1);
    expect(setPropertyCalls).toBe(4);
    expect(layer.style.getPropertyValue("--ui-depth-x")).toBe("0.000");
    expect(layer.style.getPropertyValue("--ui-depth-y")).toBe("0.000");

    // Unrelated sibling scroll must NOT invalidate the cached rect.
    const sibling = doc.createElement("div");
    doc.body.appendChild(sibling);
    sibling.dispatchEvent(new win.Event("scroll", { bubbles: false }));
    mount.dispatchEvent(new win.MouseEvent("pointermove", { clientX: 0, clientY: 0, bubbles: true }));
    raf.flush();
    expect(rectReads).toBe(1);

    // ResizeObserver invalidates cached rect -> next frame re-reads once with updated width.
    rectWidth = 400;
    roCallback?.([{ target: mount } as unknown as ResizeObserverEntry], {} as ResizeObserver);
    mount.dispatchEvent(new win.MouseEvent("pointermove", { clientX: 200, clientY: 50, bubbles: true }));
    raf.flush();
    expect(rectReads).toBe(2);
    expect(layer.style.getPropertyValue("--ui-depth-x")).toBe("0.000");

    // Ancestor scroll invalidates cached rect too.
    doc.getElementById("scroller")!.dispatchEvent(new win.Event("scroll", { bubbles: false }));
    mount.dispatchEvent(new win.MouseEvent("pointermove", { clientX: 400, clientY: 100, bubbles: true }));
    raf.flush();
    expect(rectReads).toBe(3);
  });
});

describe("Wave 42: DiffToolbar useAnchoredPopover passive, ancestor-filtered, rAF-coalesced", () => {
  test("ignores non-ancestor scrolls and coalesces ancestor scrolls into one rAF read", async () => {
    const { win, doc } = installDom(
      "<!doctype html><html><body><div id='ancestor'><div id='root'></div></div><div id='unrelated'></div></body></html>",
    );
    const raf = makeControllableRaf(win);
    class MockRO {
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    win.ResizeObserver = MockRO as unknown as typeof ResizeObserver;
    scope.ResizeObserver = MockRO;

    const listenerOpts: Array<{ type: string; options: unknown }> = [];
    const origAdd = win.addEventListener.bind(win);
    win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
      if (type === "scroll" || type === "resize") listenerOpts.push({ type, options });
      return origAdd(type, listener, options as AddEventListenerOptions);
    }) as typeof win.addEventListener;

    const { SourceMenu } = await import("../src/DiffToolbar");
    const mount = doc.getElementById("root")!;
    root = createRoot(mount);
    await act(async () =>
      root!.render(
        <SourceMenu
          additions={3}
          deletions={1}
          label={(key) => key}
          model={{
            selected: { id: "uncommitted", text: "Uncommitted", target: null, checked: true },
            sections: [[{ id: "uncommitted", text: "Uncommitted", target: null, checked: true }]],
          }}
          onSelect={() => {}}
        />,
      ),
    );

    const trigger = mount.querySelector<HTMLButtonElement>("button")!;
    let rectReads = 0;
    trigger.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        x: 20,
        y: 12,
        left: 20,
        top: 12,
        right: 160,
        bottom: 40,
        width: 140,
        height: 28,
        toJSON() {},
      } as DOMRect;
    };

    // Open the source menu popover and drain mount-time rAFs (e.g. two-frame popupSettle).
    await act(async () => {
      trigger.click();
    });
    for (let i = 0; i < 4 && raf.pendingCount() > 0; i += 1) {
      await act(async () => raf.flush());
    }
    expect(raf.pendingCount()).toBe(0);
    const readsAfterOpen = rectReads;
    expect(readsAfterOpen).toBeGreaterThanOrEqual(1);
    expect(
      listenerOpts.some((l) => l.type === "resize" && (l.options as AddEventListenerOptions)?.passive === true),
    ).toBe(true);
    expect(
      listenerOpts.some(
        (l) =>
          l.type === "scroll" &&
          (l.options as AddEventListenerOptions)?.capture === true &&
          (l.options as AddEventListenerOptions)?.passive === true,
      ),
    ).toBe(true);

    // 50 scroll events from an unrelated scroller: 0 rAFs scheduled, 0 layout reads.
    const unrelated = doc.getElementById("unrelated")!;
    for (let i = 0; i < 50; i += 1) {
      unrelated.dispatchEvent(new win.Event("scroll", { bubbles: false }));
    }
    expect(raf.pendingCount()).toBe(0);
    expect(rectReads).toBe(readsAfterOpen);

    // 20 scroll events from an ancestor containing the anchor within one frame: 1 rAF, 1 layout read on flush.
    const ancestor = doc.getElementById("ancestor")!;
    for (let i = 0; i < 20; i += 1) {
      ancestor.dispatchEvent(new win.Event("scroll", { bubbles: false }));
    }
    expect(raf.pendingCount()).toBe(1);
    expect(rectReads).toBe(readsAfterOpen);
    await act(async () => raf.flush());
    expect(rectReads).toBe(readsAfterOpen + 1);
  });
});

describe("Wave 42: Bounded LRU RAM caches", () => {
  test("headerState.stateSince is LRU-bounded to MAX_PR_STATE_SINCE", async () => {
    const {
      MAX_PR_STATE_SINCE,
      pullRequestStateSince,
      pullRequestStateSinceSizeForTests,
      setHeaderState,
      resetHeaderStateForTests,
    } = await import("../src/agent-session/acpmux/header/headerState");
    resetHeaderStateForTests();

    const total = MAX_PR_STATE_SINCE + 100;
    for (let i = 1; i <= MAX_PR_STATE_SINCE; i += 1) {
      setHeaderState({
        version: i,
        pullRequest: {
          url: `https://github.com/org/repo/pull/${i}`,
          number: i,
          state: "open",
        },
      });
    }
    expect(pullRequestStateSinceSizeForTests()).toBe(MAX_PR_STATE_SINCE);

    // Promote PR #1 to MRU before overflowing.
    const keptTs = pullRequestStateSince("https://github.com/org/repo/pull/1");
    expect(keptTs).toBeDefined();

    for (let i = MAX_PR_STATE_SINCE + 1; i <= total; i += 1) {
      setHeaderState({
        version: i,
        pullRequest: {
          url: `https://github.com/org/repo/pull/${i}`,
          number: i,
          state: "open",
        },
      });
    }
    expect(pullRequestStateSinceSizeForTests()).toBe(MAX_PR_STATE_SINCE);
    // PR #1 survived due to LRU hit promotion; PR #2 (oldest untouched) was evicted.
    expect(pullRequestStateSince("https://github.com/org/repo/pull/1")).toBe(keptTs);
    expect(pullRequestStateSince("https://github.com/org/repo/pull/2")).toBeUndefined();
    resetHeaderStateForTests();
  });

  test("restoredDraft replaced and copySlots caches are LRU-bounded to MAX_RESTORED_DRAFT_ENTRIES", async () => {
    const { win, doc } = installDom();
    const {
      MAX_RESTORED_DRAFT_ENTRIES,
      replacedRestoredDraft,
      resetRestoredDraftsForTests,
      restoredDraftCacheSizesForTests,
      restoredStripSlot,
    } = await import("../src/agent-session/acpmux/chatSnapshot/restoredDraft");
    resetRestoredDraftsForTests();

    const host = doc.createElement("cmux-chat-snapshot");
    const shadow = host.attachShadow({ mode: "open" });
    shadow.innerHTML = "<div class='acpmux-composer'><div class='acpmux-composer-strip-placeholder'></div></div>";
    doc.body.appendChild(host);

    const globals = win as unknown as Record<string, unknown>;
    for (let i = 0; i < MAX_RESTORED_DRAFT_ENTRIES + 80; i += 1) {
      const id = `session-${i}`;
      replacedRestoredDraft(id);
      globals.__cmuxRestoredChat = id;
      expect(restoredStripSlot(id, doc)).toBe(true);
    }

    const sizes = restoredDraftCacheSizesForTests();
    expect(sizes.replaced).toBe(MAX_RESTORED_DRAFT_ENTRIES);
    expect(sizes.copySlots).toBe(MAX_RESTORED_DRAFT_ENTRIES);
    resetRestoredDraftsForTests();
  });

  test("newChatEntrance played set is LRU-bounded to MAX_PLAYED_ENTRANCES", async () => {
    const {
      MAX_PLAYED_ENTRANCES,
      claimNewChatEntrance,
      playedNewChatEntranceCountForTests,
      resetNewChatEntranceClaims,
    } = await import("../src/agent-session/acpmux/newChatEntrance");
    resetNewChatEntranceClaims();

    for (let i = 0; i < MAX_PLAYED_ENTRANCES; i += 1) {
      expect(claimNewChatEntrance(`chat-${i}`)).toBe(true);
    }
    // Refresh chat-0 so it moves to MRU.
    expect(claimNewChatEntrance("chat-0")).toBe(false);

    for (let i = MAX_PLAYED_ENTRANCES; i < MAX_PLAYED_ENTRANCES + 50; i += 1) {
      expect(claimNewChatEntrance(`chat-${i}`)).toBe(true);
    }
    expect(playedNewChatEntranceCountForTests()).toBe(MAX_PLAYED_ENTRANCES);
    // chat-0 was promoted so it is still remembered as played; chat-1 was evicted.
    expect(claimNewChatEntrance("chat-0")).toBe(false);
    expect(claimNewChatEntrance("chat-1")).toBe(true);
    resetNewChatEntranceClaims();
  });
});
