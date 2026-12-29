import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useLayoutEffect, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

type ROEntry = { target: Element; contentRect: DOMRectReadOnly };
type ResizeHarness = {
  trigger: (targets: Element[]) => void;
};

function makeRect(left: number, top: number, width: number, height: number): DOMRect {
  return {
    x: left,
    y: top,
    left,
    top,
    width,
    height,
    right: left + width,
    bottom: top + height,
    toJSON() {
      return {};
    },
  } as DOMRect;
}

function installJsdomDom(html = `<div id="root"></div>`) {
  const dom = new JSDOM(`<!doctype html><html><body>${html}</body></html>`, { url: "https://cmux.test/" });
  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "HTMLButtonElement",
    "Element",
    "Node",
    "ResizeObserver",
    "IntersectionObserver",
    "MutationObserver",
    "Event",
    "CustomEvent",
    "MouseEvent",
    "KeyboardEvent",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
    "getComputedStyle",
  ] as const;
  const saved = keys.map((k) => [k, k in scope, scope[k]] as const);
  Object.defineProperty(dom.window.document, "visibilityState", { value: "visible", configurable: true });
  Object.defineProperty(dom.window.document, "hidden", { value: false, configurable: true });
  const w = dom.window as unknown as Record<string, unknown>;
  w.matchMedia = () => ({
    matches: false,
    media: "",
    addEventListener() {},
    removeEventListener() {},
    addListener() {},
    removeListener() {},
    dispatchEvent: () => false,
  });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    HTMLButtonElement: dom.window.HTMLButtonElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    MutationObserver: dom.window.MutationObserver,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 1;
    },
    cancelAnimationFrame: () => {},
    IS_REACT_ACT_ENVIRONMENT: true,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IntersectionObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  w.requestAnimationFrame = scope.requestAnimationFrame;
  w.cancelAnimationFrame = scope.cancelAnimationFrame;
  w.IntersectionObserver = scope.IntersectionObserver;
  return {
    dom,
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

describe("Wave 20 zero-shift caretInView, BranchBasePicker, EmojiMenu, QueueScreen, viewer, and NeedsYou", () => {
  let cleanup: (() => Promise<void> | void) | undefined;

  afterEach(async () => {
    const fn = cleanup;
    cleanup = undefined;
    await fn?.();
  });

  test("caretInView defers scrollTop adjustment to Phase 2 and ignores hidden 0x0 collapse", async () => {
    const env = installJsdomDom(`<div class="acpmux-md-field"><div class="ProseMirror">hello</div></div>`);
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { caretInView } = await import("../src/agent-session/acpmux/composer/caretInView");

    const scroller = document.querySelector<HTMLElement>(".acpmux-md-field")!;
    const editorDom = document.querySelector<HTMLElement>(".ProseMirror")!;

    let domWidth = 400;
    let scrollerHeight = 100;
    let caretTop = 60;
    let caretBottom = 80;
    const origClientWidth = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    const origClientHeight = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    const origRect = HTMLElement.prototype.getBoundingClientRect;

    Object.defineProperty(editorDom, "clientWidth", { configurable: true, get: () => domWidth });
    Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => scrollerHeight });
    scroller.getBoundingClientRect = () => makeRect(0, 0, domWidth, scrollerHeight);
    scroller.scrollTop = 10;

    const fakeView = {
      dom: editorDom,
      state: { selection: { head: 1 } },
      hasFocus: () => true,
      coordsAtPos: () => ({ top: caretTop, bottom: caretBottom, left: 0, right: 0 }),
    };

    const plugin = caretInView(8);
    const pluginView = plugin.spec.view!(fakeView as never);

    cleanup = async () => {
      pluginView.destroy?.();
      if (origClientWidth) Object.defineProperty(HTMLElement.prototype, "clientWidth", origClientWidth);
      if (origClientHeight) Object.defineProperty(HTMLElement.prototype, "clientHeight", origClientHeight);
      HTMLElement.prototype.getBoundingClientRect = origRect;
      await env.restore();
    };

    // Initial observation records baseline dimensions without scrolling.
    harness.trigger([editorDom]);
    expect(scroller.scrollTop).toBe(10);

    // Narrowing column pushes caret below viewport bottom (bottom=130 > 100-8=92 => delta=+38).
    const probe = document.createElement("div");
    document.body.appendChild(probe);
    let scrollTopInPhase1 = -1;
    const stopProbe = observeElementResize(probe, () => {
      scrollTopInPhase1 = scroller.scrollTop;
    });

    domWidth = 300;
    caretTop = 110;
    caretBottom = 130;
    harness.trigger([editorDom, probe]);

    // Phase 1 sibling probe must see unmodified scrollTop (zero Phase-1 writes).
    expect(scrollTopInPhase1).toBe(10);
    // Phase 2 commits the reveal delta (10 + 38 = 48).
    expect(scroller.scrollTop).toBe(48);

    // Hidden-tab 0x0 collapse must NOT overwrite cached width/height or scroll when returning to same size.
    domWidth = 0;
    scrollerHeight = 0;
    caretTop = 200;
    caretBottom = 220;
    harness.trigger([editorDom, scroller]);
    expect(scroller.scrollTop).toBe(48);

    // Returning to previous size (300x100) must NOT see a spurious dimension change.
    domWidth = 300;
    scrollerHeight = 100;
    harness.trigger([editorDom, scroller]);
    expect(scroller.scrollTop).toBe(48);

    stopProbe();
  });

  test("BranchBasePicker tracks split-pane anchor ResizeObserver in Phase 2 and ignores hidden 0x0 collapse", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { BranchBasePicker, resetLastKnownRefsForTests } = await import("../src/BranchBasePicker");

    Object.defineProperty(window, "innerWidth", { value: 1200, configurable: true });
    Object.defineProperty(window, "innerHeight", { value: 800, configurable: true });

    let buttonRect = makeRect(100, 40, 140, 28);
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList.contains("base-picker-button")) return buttonRect;
      return origRect.call(this);
    };

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      resetLastKnownRefsForTests();
      HTMLElement.prototype.getBoundingClientRect = origRect;
      await env.restore();
    };

    const picker = {
      repoRoot: "/repo",
      headRef: "feature",
      currentRef: "main",
      currentReason: "default",
      confidence: "high" as const,
      aheadBehind: { ahead: 1, behind: 0 },
      refsURL: "/refs",
      regenerateURLTemplate: "/regen/{ref}",
    };
    const transport = {
      branchList: async () => ({ groups: [] }),
    };

    act(() => {
      root = createRoot(mount);
      root.render(
        <BranchBasePicker
          picker={picker}
          transport={transport as never}
          label={(key) => String(key)}
          onNavigate={() => {}}
        />,
      );
    });

    const button = mount.querySelector<HTMLButtonElement>(".base-picker-button")!;
    expect(button).not.toBeNull();
    act(() => {
      button.click();
    });

    const popover = document.body.querySelector<HTMLElement>(".base-picker-popover");
    expect(popover).not.toBeNull();
    expect(popover!.style.left).toBe("100px");

    const probe = document.createElement("div");
    document.body.appendChild(probe);
    let leftInPhase1 = "";
    const stopProbe = observeElementResize(probe, () => {
      leftInPhase1 = document.body.querySelector<HTMLElement>(".base-picker-popover")?.style.left ?? "";
    });

    // Split-pane drag moves button from left=100 to left=320 without firing window.resize.
    buttonRect = makeRect(320, 40, 140, 28);
    act(() => {
      harness.trigger([button, probe]);
    });
    expect(leftInPhase1).toBe("100px");
    expect(document.body.querySelector<HTMLElement>(".base-picker-popover")?.style.left).toBe("320px");

    // Hidden-tab 0x0 collapse must NOT snap popover to left=8px.
    buttonRect = makeRect(0, 0, 0, 0);
    act(() => {
      harness.trigger([button]);
    });
    expect(document.body.querySelector<HTMLElement>(".base-picker-popover")?.style.left).toBe("320px");

    stopProbe();
  });

  test("EmojiMenu scrolls active match into view synchronously in useLayoutEffect before paint", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    const { EmojiMenu } = await import("../src/agent-session/acpmux/EmojiMenu");

    const scrolledIds: string[] = [];
    const origScrollIntoView = HTMLElement.prototype.scrollIntoView;
    HTMLElement.prototype.scrollIntoView = function () {
      scrolledIds.push(this.id);
    };

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      HTMLElement.prototype.scrollIntoView = origScrollIntoView;
      await env.restore();
    };

    const matches = [
      { key: "rocket", code: "rocket", emoji: "🚀" },
      { key: "fire", code: "fire", emoji: "🔥" },
    ];
    let countDuringLayout = -1;
    function LayoutProbe({ children }: { children: ReactNode }) {
      useLayoutEffect(() => {
        countDuringLayout = scrolledIds.length;
      });
      return <>{children}</>;
    }

    act(() => {
      root = createRoot(mount);
      root.render(
        <LayoutProbe>
          <EmojiMenu look="wide" matches={matches as never} active={0} back={1} onHover={() => {}} onPick={() => {}} />
        </LayoutProbe>,
      );
    });
    expect(countDuringLayout).toBe(1);
    expect(scrolledIds).toEqual(["acpmux-emoji-0"]);

    countDuringLayout = -1;
    act(() => {
      root!.render(
        <LayoutProbe>
          <EmojiMenu look="wide" matches={matches as never} active={1} back={1} onHover={() => {}} onPick={() => {}} />
        </LayoutProbe>,
      );
    });
    expect(countDuringLayout).toBe(2);
    expect(scrolledIds).toEqual(["acpmux-emoji-0", "acpmux-emoji-1"]);
  });
});
