import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { afterEach, beforeEach, describe, expect, mock, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { LooksGalleryView } from "../src/pages/settings/components/LooksGalleryCard";
import type { LookPreview, LooksGallery } from "../src/pages/settings/ops";
import { markdownSurface, type MarkdownAnnotationHost } from "../src/pages/markdown/markdownAnnotationSurface";
import { markdownFindTarget } from "../src/pages/markdown/markdownFind";
import { fitTooltipWidth } from "../src/ui/tooltipFit";

describe("Wave 63 hidden-tab guards", () => {
  let dom: JSDOM;
  let roots: Root[] = [];
  const savedGlobals: Array<[string, PropertyDescriptor | undefined]> = [];

  const installGlobal = (name: string, value: unknown) => {
    savedGlobals.push([name, Object.getOwnPropertyDescriptor(globalThis, name)]);
    Object.defineProperty(globalThis, name, {
      configurable: true,
      writable: true,
      value,
    });
  };

  const setPageHidden = (hidden: boolean) => {
    if (hidden) {
      dom.window.document.documentElement.setAttribute("data-cmux-page-hidden", "1");
    } else {
      dom.window.document.documentElement.removeAttribute("data-cmux-page-hidden");
    }
  };

  const flushMutations = async () => {
    await act(async () => {
      await Promise.resolve();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  };

  const createHost = () => {
    const host = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(host);
    const root = createRoot(host);
    roots.push(root);
    return { host, root };
  };

  beforeEach(() => {
    dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    installGlobal("window", dom.window);
    installGlobal("document", dom.window.document);
    installGlobal("navigator", dom.window.navigator);
    installGlobal("HTMLElement", dom.window.HTMLElement);
    installGlobal("Element", dom.window.Element);
    installGlobal("Node", dom.window.Node);
    installGlobal("NodeFilter", dom.window.NodeFilter);
    installGlobal(
      "DOMRect",
      class FakeDOMRect {
        x: number;
        y: number;
        width: number;
        height: number;
        left: number;
        top: number;
        right: number;
        bottom: number;
        constructor(x = 0, y = 0, width = 0, height = 0) {
          this.x = x;
          this.y = y;
          this.width = width;
          this.height = height;
          this.left = x;
          this.top = y;
          this.right = x + width;
          this.bottom = y + height;
        }
        toJSON() {
          return { x: this.x, y: this.y, width: this.width, height: this.height };
        }
      },
    );
    installGlobal("Range", dom.window.Range);
    installGlobal("MutationObserver", dom.window.MutationObserver);
    installGlobal("Event", dom.window.Event);
    installGlobal("getComputedStyle", dom.window.getComputedStyle.bind(dom.window));
    roots = [];
  });

  afterEach(async () => {
    for (const root of roots) {
      await act(async () => {
        root.unmount();
      });
    }
    roots = [];
    for (let i = savedGlobals.length - 1; i >= 0; i -= 1) {
      const [name, desc] = savedGlobals[i]!;
      if (desc) Object.defineProperty(globalThis, name, desc);
      else delete (globalThis as Record<string, unknown>)[name];
    }
    savedGlobals.length = 0;
    dom.window.close();
  });

  test("fitTooltipWidth defers layout reads until visible and cancels if closed while hidden", async () => {
    const tip = dom.window.document.createElement("div");
    tip.textContent = "Short tooltip text";
    dom.window.document.body.appendChild(tip);

    let gBcrCalls = 0;
    tip.getBoundingClientRect = () => {
      gBcrCalls += 1;
      return {
        left: 0,
        top: 0,
        right: 120,
        bottom: 24,
        width: 120,
        height: 24,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    setPageHidden(true);
    tip.style.width = "180px";
    fitTooltipWidth(tip, 320);
    expect(gBcrCalls).toBe(0);
    expect(tip.style.width).toBe("180px");

    // Returning to visible automatically runs the deferred fit so updated text is re-measured.
    setPageHidden(false);
    await flushMutations();
    expect(gBcrCalls).toBeGreaterThan(0);

    // If the popup closes (disconnects) before visibility returns, the deferred fit does nothing.
    const readsAfterVisible = gBcrCalls;
    setPageHidden(true);
    await flushMutations();
    fitTooltipWidth(tip, 320);
    tip.remove();
    setPageHidden(false);
    await flushMutations();
    expect(gBcrCalls).toBe(readsAfterVisible);
  });

  test("LooksGalleryView defers preview intersection observer and reveal scrollIntoView until page is visible", async () => {
    const observed = new Set<Element>();
    const callbacks = new Map<Element, IntersectionObserverCallback>();

    class FakeIntersectionObserver {
      private cb: IntersectionObserverCallback;
      constructor(cb: IntersectionObserverCallback) {
        this.cb = cb;
      }
      observe(el: Element) {
        observed.add(el);
        callbacks.set(el, this.cb);
      }
      unobserve(el: Element) {
        observed.delete(el);
        callbacks.delete(el);
      }
      disconnect() {
        observed.clear();
        callbacks.clear();
      }
      takeRecords(): IntersectionObserverEntry[] {
        return [];
      }
    }
    (dom.window as unknown as { IntersectionObserver: unknown }).IntersectionObserver = FakeIntersectionObserver;
    installGlobal("IntersectionObserver", FakeIntersectionObserver);

    let scrollIntoViewCalls = 0;
    dom.window.HTMLElement.prototype.scrollIntoView = () => {
      scrollIntoViewCalls += 1;
    };

    const loadPreview = mock(async (id: string, scheme: "light" | "dark"): Promise<LookPreview | null> => ({
      id,
      scheme,
      path: `/tmp/${id}.png`,
      dataUrl: "data:image/png;base64,iVBORw0KGgo=",
      cached: true,
    }));

    const gallery: LooksGallery = {
      looks: [
        {
          id: "manaflow-ai/sample-look",
          name: "Sample Look",
          tagline: "Clean slate",
          repo: "manaflow-ai/sample-look",
          tags: ["clean"],
          installed: null,
        },
      ],
      stack: [],
    };
    const actions = {
      onInstall: () => {},
      onToggle: () => {},
      onMove: () => {},
      onRemove: () => {},
    };
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });

    setPageHidden(true);
    const { root } = createHost();
    await act(async () => {
      root.render(
        <QueryClientProvider client={client}>
          <LooksGalleryView
            gallery={gallery}
            reveal
            scheme="dark"
            loadPreview={loadPreview}
            actions={actions}
            onConfirmInstall={() => {}}
            onCancelInstall={() => {}}
            onConfirmRemove={() => {}}
            onCancelRemove={() => {}}
          />
        </QueryClientProvider>,
      );
    });
    await flushMutations();

    // While hidden, neither IntersectionObserver nor reveal scrollIntoView nor preview fetch runs.
    expect(observed.size).toBe(0);
    expect(scrollIntoViewCalls).toBe(0);
    expect(loadPreview).not.toHaveBeenCalled();

    // Returning to visible runs reveal scrollIntoView and attaches the IntersectionObserver.
    setPageHidden(false);
    await flushMutations();
    expect(scrollIntoViewCalls).toBe(1);
    expect(observed.size).toBe(1);

    const [previewEl] = [...observed];
    const cb = callbacks.get(previewEl!)!;
    await act(async () => {
      cb([{ target: previewEl!, isIntersecting: true } as IntersectionObserverEntry], {} as IntersectionObserver);
    });
    await flushMutations();
    expect(loadPreview).toHaveBeenCalledTimes(1);
  });

  test("markdownFindTarget skips hidden layout reads in anchor and show", () => {
    const scroller = dom.window.document.createElement("div");
    const docEl = dom.window.document.createElement("div");
    const p1 = dom.window.document.createElement("p");
    p1.textContent = "Alpha needle beta";
    const p2 = dom.window.document.createElement("p");
    p2.textContent = "Second needle line";
    docEl.append(p1, p2);
    scroller.appendChild(docEl);
    dom.window.document.body.appendChild(scroller);

    let scrollerReads = 0;
    scroller.getBoundingClientRect = () => {
      scrollerReads += 1;
      return {
        left: 0,
        top: 0,
        right: 600,
        bottom: 400,
        width: 600,
        height: 400,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    const makeLineRect = (top: number) =>
      ({
        left: 0,
        top,
        right: 400,
        bottom: top + 24,
        width: 400,
        height: 24,
        x: 0,
        y: top,
        toJSON: () => ({}),
      }) as DOMRect;
    p1.getBoundingClientRect = () => makeLineRect(-100);
    p2.getBoundingClientRect = () => makeLineRect(500);

    const origRangeGbcr = dom.window.Range.prototype.getBoundingClientRect;
    let rangeReads = 0;
    dom.window.Range.prototype.getBoundingClientRect = function () {
      rangeReads += 1;
      return makeLineRect(500);
    };

    try {
      const target = markdownFindTarget({
        mode: () => "rich",
        doc: () => docEl,
        scroller: () => scroller,
        source: () => null,
      });
      const matches = target.findMatches("needle", false);
      expect(matches.length).toBe(2);

      setPageHidden(true);
      scroller.scrollTop = 42;
      expect(target.caret()).toEqual({ lineNumber: 1, column: 1 });
      target.show(matches, 1);
      expect(scrollerReads).toBe(0);
      expect(rangeReads).toBe(0);
      expect(scroller.scrollTop).toBe(42);

      // Clear active match so caret() measures visible blocks once page is visible again.
      target.show([], 0);
      setPageHidden(false);
      expect(target.caret()).toEqual({ lineNumber: 2, column: 1 });
      target.show(matches, 1);
      expect(scrollerReads).toBeGreaterThan(0);
      expect(rangeReads).toBeGreaterThan(0);
    } finally {
      dom.window.Range.prototype.getBoundingClientRect = origRangeGbcr;
    }
  });

  test("markdownSurface skips hidden candidate, clip, and bounds layout reads", () => {
    const scroller = dom.window.document.createElement("div");
    const rootEl = dom.window.document.createElement("div");
    const p = dom.window.document.createElement("p");
    p.textContent = "Annotate this phrase cleanly";
    rootEl.appendChild(p);
    scroller.appendChild(rootEl);
    dom.window.document.body.appendChild(scroller);

    let scrollerReads = 0;
    scroller.getBoundingClientRect = () => {
      scrollerReads += 1;
      return {
        left: 20,
        top: 30,
        right: 620,
        bottom: 430,
        width: 600,
        height: 400,
        x: 20,
        y: 30,
        toJSON: () => ({}),
      } as DOMRect;
    };

    const range = dom.window.document.createRange();
    range.setStart(p.firstChild!, 0);
    range.setEnd(p.firstChild!, 8);
    const sel = dom.window.document.getSelection()!;
    sel.removeAllRanges();
    sel.addRange(range);

    let clientRectReads = 0;
    const origGetClientRects = dom.window.Range.prototype.getClientRects;
    dom.window.Range.prototype.getClientRects = function () {
      clientRectReads += 1;
      return [
        {
          left: 24,
          top: 40,
          right: 120,
          bottom: 60,
          width: 96,
          height: 20,
          x: 24,
          y: 40,
          toJSON: () => ({}),
        } as DOMRect,
      ] as unknown as DOMRectList;
    };

    try {
      const host: MarkdownAnnotationHost = {
        root: () => rootEl,
        scroller: () => scroller,
        path: () => "/tmp/readme.md",
        lines: () => ({ startLine: 1, endLine: 1 }),
        annotate: () => {},
        sendTargets: async () => null,
        sendAll: async () => true,
      };
      const surface = markdownSurface(host);

      setPageHidden(true);
      expect(surface.candidate(dom.window.document)).toBeUndefined();
      expect(surface.clip(dom.window.document, p)).toEqual({ top: 0, bottom: dom.window.innerHeight });
      expect(surface.bounds(dom.window.document, p)).toEqual({ left: 0, right: dom.window.innerWidth });
      expect(scrollerReads).toBe(0);
      expect(clientRectReads).toBe(0);

      setPageHidden(false);
      expect(surface.candidate(dom.window.document)?.text).toBe("Annotate");
      expect(surface.clip(dom.window.document, p)).toEqual({ top: 30, bottom: 430 });
      expect(surface.bounds(dom.window.document, p)).toEqual({ left: 20, right: 620 });
      expect(scrollerReads).toBe(2);
      expect(clientRectReads).toBeGreaterThan(0);
    } finally {
      dom.window.Range.prototype.getClientRects = origGetClientRects;
    }
  });
});
