// l10n-allow-file: unit test fixtures for moreBelow.ts.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { MORE_ABOVE, MORE_BELOW, useMoreBelow } from "./moreBelow";

function setupDom() {
  const dom = new JSDOM("<!doctype html><div id='root'></div>", { pretendToBeVisual: true });
  const { window } = dom;
  let roCreated = 0;
  let roDisconnected = 0;
  const observed = new Set<Element>();
  let lastCallback: ResizeObserverCallback | undefined;
  class FakeResizeObserver {
    constructor(cb: ResizeObserverCallback) {
      roCreated += 1;
      lastCallback = cb;
    }
    observe(target: Element) {
      observed.add(target);
    }
    unobserve(target: Element) {
      observed.delete(target);
    }
    disconnect() {
      roDisconnected += 1;
      observed.clear();
    }
  }
  (window as unknown as { ResizeObserver: unknown }).ResizeObserver = FakeResizeObserver;
  const scope = globalThis as Record<string, unknown>;
  const keys = ["window", "document", "HTMLElement", "Element", "Node", "IS_REACT_ACT_ENVIRONMENT"] as const;
  const saved = keys.map((k) => [k, k in scope, scope[k]] as const);
  Object.assign(scope, {
    window,
    document: window.document,
    HTMLElement: window.HTMLElement,
    Element: window.Element,
    Node: window.Node,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return {
    dom,
    window,
    stats: () => ({ roCreated, roDisconnected, observedCount: observed.size }),
    fireResize: (targets: Element[]) =>
      lastCallback?.(
        targets.map((target) => ({ target }) as ResizeObserverEntry),
        {} as ResizeObserver,
      ),
    cleanup: () => {
      dom.window.close();
      for (const [k, had, val] of saved) {
        if (had) scope[k] = val;
        else delete scope[k];
      }
    },
  };
}

let activeCleanup: (() => void) | undefined;
afterEach(() => {
  activeCleanup?.();
  activeCleanup = undefined;
});

describe("useMoreBelow", () => {
  test("shares one ResizeObserver across sibling cards, avoids recreating it on content streams, and batches reads before writes", async () => {
    const env = setupDom();
    activeCleanup = env.cleanup;
    const events: string[] = [];

    function Card({ id, text }: { id: string; text: string }) {
      const ref = useMoreBelow<HTMLPreElement>(text);
      return (
        <pre ref={ref} data-card={id}>
          <code>{text}</code>
        </pre>
      );
    }

    const host = env.window.document.getElementById("root")!;
    const root = createRoot(host);

    // Instrument HTMLPreElement prototype so mount reads/writes are recorded in order.
    const proto = env.window.HTMLElement.prototype;
    const origToggle = proto.toggleAttribute;
    proto.toggleAttribute = function (this: HTMLElement, name: string, force?: boolean) {
      if (name === MORE_BELOW) events.push(`write:${this.dataset.card}`);
      return origToggle.call(this, name, force);
    };
    const origClientHeight = Object.getOwnPropertyDescriptor(proto, "clientHeight");
    const origScrollHeight = Object.getOwnPropertyDescriptor(proto, "scrollHeight");
    Object.defineProperties(proto, {
      clientHeight: {
        configurable: true,
        get(this: HTMLElement) {
          if (this.dataset.card) events.push(`read:${this.dataset.card}`);
          return 100;
        },
      },
      scrollHeight: {
        configurable: true,
        get() {
          return 400;
        },
      },
    });

    try {
      await act(async () => {
        root.render(
          <>
            <Card id="a" text="one" />
            <Card id="b" text="two" />
            <Card id="c" text="three" />
          </>,
        );
      });

      // Only one shared ResizeObserver for all three cards.
      expect(env.stats().roCreated).toBe(1);
      expect(env.stats().roDisconnected).toBe(0);

      // All reads precede the first write (zero interleaved R-W-R layout thrash).
      const firstWrite = events.findIndex((e) => e.startsWith("write:"));
      let lastRead = -1;
      for (let i = events.length - 1; i >= 0; i -= 1) {
        if (events[i]!.startsWith("read:")) {
          lastRead = i;
          break;
        }
      }
      expect(firstWrite).toBeGreaterThan(0);
      expect(lastRead).toBeLessThan(firstWrite);

      const cards = Array.from(host.querySelectorAll<HTMLElement>("[data-card]"));
      expect(cards.every((c) => c.hasAttribute(MORE_BELOW))).toBe(true);

      // Streaming 10 content chunks neither recreates ResizeObserver nor writes redundant attributes.
      events.length = 0;
      for (let i = 0; i < 10; i += 1) {
        await act(async () => {
          root.render(
            <>
              <Card id="a" text="one" />
              <Card id="b" text="two" />
              <Card id="c" text={`three-${i}`} />
            </>,
          );
        });
      }
      expect(env.stats().roCreated).toBe(1);
      expect(env.stats().roDisconnected).toBe(0);
      expect(events.filter((e) => e.startsWith("write:"))).toEqual([]);

      // Mid-scroll events with unchanged overflow perform zero attribute writes.
      events.length = 0;
      cards[0]!.scrollTop = 40;
      cards[0]!.dispatchEvent(new env.window.Event("scroll"));
      cards[0]!.scrollTop = 80;
      cards[0]!.dispatchEvent(new env.window.Event("scroll"));
      expect(events.filter((e) => e.startsWith("write:"))).toEqual([]);

      // Scrolling away from the top marks MORE_ABOVE and scrolling back clears it.
      await new Promise((resolve) => env.window.requestAnimationFrame(() => resolve(undefined)));
      expect(cards[0]!.hasAttribute(MORE_ABOVE)).toBe(true);
      cards[0]!.scrollTop = 0;
      cards[0]!.dispatchEvent(new env.window.Event("scroll"));
      await new Promise((resolve) => env.window.requestAnimationFrame(() => resolve(undefined)));
      expect(cards[0]!.hasAttribute(MORE_ABOVE)).toBe(false);

      // Unmounting cleans up all observed targets.
      await act(async () => {
        root.unmount();
      });
      expect(env.stats().observedCount).toBe(0);
    } finally {
      proto.toggleAttribute = origToggle;
      if (origClientHeight) Object.defineProperty(proto, "clientHeight", origClientHeight);
      if (origScrollHeight) Object.defineProperty(proto, "scrollHeight", origScrollHeight);
    }
  });
});
