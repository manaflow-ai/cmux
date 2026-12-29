// Verifies runtime perf fixes in wave.ts (preserve host-owned data-cmux-page-hidden),
// Thinking.tsx (zero JSON.stringify on streaming renders), ChatFindBar/SelectionReply
// (passive + rAF-coalesced resize), motionAudit (pause when parked), and page stores/views
// (pause polls while parked and wake when data-cmux-page-hidden is removed).
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { installWave } from "../src/ui/wave";
import { Thinking } from "../src/agent-session/acpmux/conversation/Thinking";
import { ChatFindBar } from "../src/agent-session/acpmux/conversation/ChatFindBar";
import { startMotionAudit } from "../src/layout/motionAudit";
import { GitHubStore } from "../src/pages/github/store";
import { IssuesStore } from "../src/pages/github/issuesStore";
import { BillingStore } from "../src/pages/chief-usage/billing";
import { FeaturesView } from "../src/pages/apps/FeaturesView";
import type { PageClient } from "../src/pages/shared/pageClient";

function withDom<T>(html: string, run: (dom: JSDOM) => Promise<T> | T): Promise<T> {
  const dom = new JSDOM(html, { url: "https://cmux.test/" });
  const { window } = dom;
  const scope = globalThis as Record<string, unknown>;
  const globals: Record<string, unknown> = {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    HTMLInputElement: window.HTMLInputElement,
    Element: window.Element,
    Node: window.Node,
    Event: window.Event,
    CustomEvent: window.CustomEvent,
    MutationObserver: window.MutationObserver,
    getComputedStyle: window.getComputedStyle.bind(window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  const saved = Object.keys(globals).map((k) => [k, k in scope, scope[k]] as const);
  Object.assign(scope, globals);
  return Promise.resolve()
    .then(() => run(dom))
    .finally(() => {
      for (const [k, existed, prev] of saved) {
        if (existed) scope[k] = prev;
        else delete scope[k];
      }
      dom.window.close();
    });
}

describe("wave, Thinking dwell, passive resize, and parked-page visibility", () => {
  test("installWave preserves host-owned data-cmux-page-hidden while still tracking visibilityState", async () => {
    await withDom("<!doctype html><html><body></body></html>", ({ window }) => {
      const doc = window.document;
      let vis: DocumentVisibilityState = "visible";
      Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => vis });

      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      installWave(doc);
      expect(doc.documentElement.hasAttribute(PAGE_HIDDEN_ATTRIBUTE)).toBe(true);

      doc.dispatchEvent(new window.Event("visibilitychange"));
      expect(doc.documentElement.hasAttribute(PAGE_HIDDEN_ATTRIBUTE)).toBe(true);

      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      vis = "hidden";
      doc.dispatchEvent(new window.Event("visibilitychange"));
      expect(doc.documentElement.hasAttribute(PAGE_HIDDEN_ATTRIBUTE)).toBe(true);
      vis = "visible";
      doc.dispatchEvent(new window.Event("visibilitychange"));
      expect(doc.documentElement.hasAttribute(PAGE_HIDDEN_ATTRIBUTE)).toBe(false);
    });
  });

  test("Thinking useLineDwell runs zero JSON.stringify calls across steady streaming renders", async () => {
    await withDom("<!doctype html><html><body><div id=root></div></body></html>", async ({ window }) => {
      const root = createRoot(window.document.getElementById("root")!);
      let now = 1_000;
      const clock = () => now;
      await act(async () => {
        root.render(<Thinking doing="Reading file" call="call-1" liveAgentNames={["alpha", "beta"]} now={clock} />);
      });
      let stringifyCalls = 0;
      const realStringify = JSON.stringify;
      JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
        // React 19 dev mode logs scalar prop diffs via logComponentRender; count any
        // non-scalar or Thinking.tsx call (saysKey serialized a 13-element array).
        if (Array.isArray(args[0]) || (new Error().stack ?? "").includes("Thinking.tsx")) {
          stringifyCalls += 1;
        }
        return realStringify(...args);
      }) as typeof JSON.stringify;
      try {
        for (let i = 0; i < 20; i += 1) {
          now += 50;
          await act(async () => {
            root.render(
              <Thinking
                doing="Reading file"
                call="call-1"
                liveAgentNames={["alpha", "beta"]}
                heardKey={`chunk-${i}`}
                now={clock}
              />,
            );
          });
        }
      } finally {
        JSON.stringify = realStringify;
      }
      expect(stringifyCalls).toBe(0);
      await act(async () => root.unmount());
    });
  });

  test("ChatFindBar coalesces resize bursts into one rAF with a passive listener", async () => {
    await withDom(
      "<!doctype html><html><body><div class=acpmux-shell><div class=acpmux-scroll><div id=root></div></div></div></body></html>",
      async ({ window }) => {
        const frames: FrameRequestCallback[] = [];
        let cancelled = 0;
        Object.assign(window, {
          requestAnimationFrame: (cb: FrameRequestCallback) => {
            frames.push(cb);
            return frames.length;
          },
          cancelAnimationFrame: () => {
            cancelled += 1;
          },
        });
        let resizePassive: boolean | undefined;
        const realAdd = window.addEventListener.bind(window);
        window.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
          if (type === "resize" && typeof opts === "object" && opts !== null && "passive" in opts) {
            resizePassive = Boolean((opts as AddEventListenerOptions).passive);
          }
          return realAdd(type, listener, opts as AddEventListenerOptions);
        }) as typeof window.addEventListener;

        const root = createRoot(window.document.getElementById("root")!);
        await act(async () => {
          root.render(
            <ChatFindBar
              find={{
                open: true,
                query: "",
                matches: [],
                active: 0,
                pending: false,
                focusRequest: 0,
                setQuery: () => {},
                next: () => {},
                previous: () => {},
                hide: () => {},
                show: () => {},
              }}
            />,
          );
        });
        expect(resizePassive).toBe(true);
        const before = frames.length;
        for (let i = 0; i < 10; i += 1) window.dispatchEvent(new window.Event("resize"));
        expect(frames.length - before).toBe(1);
        await act(async () => root.unmount());
        expect(cancelled).toBeGreaterThanOrEqual(1);
      },
    );
  });

  test("motionAudit stays idle while parked via data-cmux-page-hidden and uses passive resize", async () => {
    await withDom("<!doctype html><html><body><div class=row></div></body></html>", async ({ window }) => {
      const doc = window.document;
      Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => "visible" });
      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");

      let rafCalls = 0;
      let resizePassive: boolean | undefined;
      const realAdd = window.addEventListener.bind(window);
      window.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
        if (type === "resize" && typeof opts === "object" && opts !== null && "passive" in opts) {
          resizePassive = Boolean((opts as AddEventListenerOptions).passive);
        }
        return realAdd(type, listener, opts as AddEventListenerOptions);
      }) as typeof window.addEventListener;
      Object.assign(window, {
        requestAnimationFrame: () => {
          rafCalls += 1;
          return rafCalls;
        },
        cancelAnimationFrame: () => {},
      });

      const audit = startMotionAudit(window as unknown as Window & typeof globalThis, () => {});
      expect(resizePassive).toBe(true);
      expect(rafCalls).toBe(0);

      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await Promise.resolve();
      expect(rafCalls).toBeGreaterThan(0);
      audit.stop();
    });
  });

  test("GitHubStore, IssuesStore, BillingStore, and FeaturesView respect data-cmux-page-hidden", async () => {
    await withDom("<!doctype html><html><body><div id=root></div></body></html>", async ({ window }) => {
      const doc = window.document;
      Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => "visible" });
      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");

      let calls = 0;
      const client: PageClient = {
        call: async () => {
          calls += 1;
          throw new Error("offline");
        },
        subscribe: async () => () => {},
        handle: () => () => {},
      };

      const scheduled: (() => void)[] = [];
      const billing = new BillingStore(client, undefined, (fn) => {
        scheduled.push(fn);
        return 0 as unknown as ReturnType<typeof setTimeout>;
      });
      await billing.load();
      expect(calls).toBe(1);
      expect(scheduled.length).toBe(0);

      const gh = new GitHubStore(client);
      const issues = new IssuesStore(client);
      expect((gh as unknown as { visible: () => boolean }).visible()).toBe(false);
      expect((issues as unknown as { visible: () => boolean }).visible()).toBe(false);

      let featureLoads = 0;
      const root = createRoot(doc.getElementById("root")!);
      await act(async () => {
        root.render(
          <FeaturesView
            snap={{
              features: [],
              featuresStatus: "ready",
              featuresUnsupported: false,
              featuresStyle: "list",
              query: "",
            }}
            store={{
              loadFeatures: async () => {
                featureLoads += 1;
              },
              setFeature: async () => {},
            }}
            strings={{ language: "en", t: (k) => k, format: (k) => k }}
          />,
        );
      });
      const initialLoads = featureLoads;
      window.dispatchEvent(new window.Event("focus"));
      expect(featureLoads).toBe(initialLoads);

      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await Promise.resolve();
      expect(featureLoads).toBe(initialLoads + 1);
      expect((gh as unknown as { visible: () => boolean }).visible()).toBe(true);
      expect((issues as unknown as { visible: () => boolean }).visible()).toBe(true);
      expect(scheduled.length).toBe(1);
      scheduled.pop()!();
      await Promise.resolve();
      expect(calls).toBe(2);
      billing.stop();
      await act(async () => root.unmount());
    });
  });
});
