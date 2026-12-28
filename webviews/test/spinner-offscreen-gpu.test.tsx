import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import { Spinner } from "../src/agent-session/acpmux/conversation/Spinner";

type FakeObserverRecord = {
  callback: IntersectionObserverCallback;
  options?: IntersectionObserverInit;
  observed: Set<Element>;
  disconnected: boolean;
};

function installDom(withIntersectionObserver: boolean) {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
    pretendToBeVisual: true,
  });
  const records: FakeObserverRecord[] = [];
  if (withIntersectionObserver) {
    class FakeIntersectionObserver {
      private record: FakeObserverRecord;
      constructor(callback: IntersectionObserverCallback, options?: IntersectionObserverInit) {
        this.record = { callback, options, observed: new Set(), disconnected: false };
        records.push(this.record);
      }
      observe(target: Element) {
        this.record.observed.add(target);
      }
      unobserve(target: Element) {
        this.record.observed.delete(target);
      }
      disconnect() {
        this.record.observed.clear();
        this.record.disconnected = true;
      }
    }
    (dom.window as unknown as Record<string, unknown>).IntersectionObserver = FakeIntersectionObserver;
  }

  const g = globalThis as unknown as Record<string, unknown>;
  const prevAct = g.IS_REACT_ACT_ENVIRONMENT;
  g.IS_REACT_ACT_ENVIRONMENT = true;
  const prevWindow = globalThis.window;
  const prevDocument = globalThis.document;
  const prevNode = globalThis.Node;
  const prevElement = globalThis.Element;
  const prevHTMLElement = globalThis.HTMLElement;
  const prevSVGElement = globalThis.SVGElement;
  globalThis.window = dom.window as unknown as Window & typeof globalThis;
  globalThis.document = dom.window.document;
  globalThis.Node = dom.window.Node;
  globalThis.Element = dom.window.Element;
  globalThis.HTMLElement = dom.window.HTMLElement;
  globalThis.SVGElement = dom.window.SVGElement;

  const restore = () => {
    g.IS_REACT_ACT_ENVIRONMENT = prevAct;
    globalThis.window = prevWindow;
    globalThis.document = prevDocument;
    globalThis.Node = prevNode;
    globalThis.Element = prevElement;
    globalThis.HTMLElement = prevHTMLElement;
    globalThis.SVGElement = prevSVGElement;
    dom.window.close();
  };

  return { dom, records, restore };
}

describe("Spinner offscreen and hidden-page GPU gating", () => {
  test("shares one IntersectionObserver per document, marks offscreen spinners, and cleans up on unmount", () => {
    const { dom, records, restore } = installDom(true);
    const container = dom.window.document.getElementById("root")!;
    const root = createRoot(container);
    try {
      act(() => {
        root.render(
          <div>
            <Spinner />
            <Spinner loading />
            <Spinner look="dots" />
          </div>,
        );
      });

      const svgs = [...container.querySelectorAll("svg.cv-spinner")];
      expect(svgs).toHaveLength(3);
      // Only the two animated spinners register with the single shared observer (dots are static).
      expect(records).toHaveLength(1);
      const record = records[0]!;
      expect(record.options).toEqual({ rootMargin: "48px", threshold: 0 });
      expect(record.observed.size).toBe(2);
      expect(record.observed.has(svgs[0]!)).toBe(true);
      expect(record.observed.has(svgs[1]!)).toBe(true);
      expect(record.observed.has(svgs[2]!)).toBe(false);

      // Initially visible (no attribute until observer reports offscreen).
      expect(svgs[0]!.hasAttribute("data-spinner-offscreen")).toBe(false);
      expect(svgs[1]!.hasAttribute("data-spinner-offscreen")).toBe(false);

      // Offscreen entry marks only the offscreen spinner so CSS tears down its compositor animation.
      record.callback(
        [
          { target: svgs[0]!, isIntersecting: false } as IntersectionObserverEntry,
          { target: svgs[1]!, isIntersecting: true } as IntersectionObserverEntry,
        ],
        {} as IntersectionObserver,
      );
      expect(svgs[0]!.hasAttribute("data-spinner-offscreen")).toBe(true);
      expect(svgs[1]!.hasAttribute("data-spinner-offscreen")).toBe(false);

      // Returning to view clears the attribute so cmux-spin restarts and realigns via animationstart.
      record.callback(
        [{ target: svgs[0]!, isIntersecting: true } as IntersectionObserverEntry],
        {} as IntersectionObserver,
      );
      expect(svgs[0]!.hasAttribute("data-spinner-offscreen")).toBe(false);

      // Unmounting all spinners disconnects the shared observer.
      act(() => {
        root.unmount();
      });
      expect(record.observed.size).toBe(0);
      expect(record.disconnected).toBe(true);
    } finally {
      restore();
    }
  });

  test("falls back cleanly when IntersectionObserver is unavailable", () => {
    const { dom, restore } = installDom(false);
    const container = dom.window.document.getElementById("root")!;
    const root = createRoot(container);
    try {
      act(() => {
        root.render(<Spinner />);
      });
      const svg = container.querySelector("svg.cv-spinner")!;
      expect(svg).not.toBeNull();
      expect(svg.hasAttribute("data-spinner-offscreen")).toBe(false);
      act(() => {
        root.unmount();
      });
    } finally {
      restore();
    }
  });

  test("spinner.css and conversation.css tear down infinite loops when page-hidden or offscreen without raising specificity over .cv-spinner--dots", () => {
    const src = path.resolve(import.meta.dir, "../src/agent-session/acpmux/conversation");
    const spinnerCss = readFileSync(path.join(src, "spinner.css"), "utf8");
    const conversationCss = readFileSync(path.join(src, "conversation.css"), "utf8");

    expect(spinnerCss).toContain(":where(:not([data-cmux-page-hidden]))");
    expect(spinnerCss).toContain(".cv-spinner:not([data-working]):where(:not([data-spinner-offscreen]))");
    expect(spinnerCss).toContain(".cv-spinner:where(:not([data-spinner-offscreen]))");
    // .cv-spinner--dots override must keep equal/higher specificity (zero-specificity :where gates on spin rules).
    expect(spinnerCss).toContain(".cv-spinner--dots");
    expect(spinnerCss).toContain("animation: none;");

    expect(conversationCss).toContain(
      ':root:not([data-status-indicators="static"]):where(:not([data-cmux-page-hidden]))[data-working-look="breathe"]',
    );
    expect(conversationCss).toContain(".cv-spinner[data-working]:where(:not([data-spinner-offscreen]))");
  });
});
